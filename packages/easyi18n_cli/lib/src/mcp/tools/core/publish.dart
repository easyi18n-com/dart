import 'dart:io';

import 'package:dart_mcp/server.dart';

import '../../../api_client.dart';
import '../../../config.dart';
import '../../../exceptions.dart';
import '../../../publish_runner.dart';
import '../../../security.dart';
import '../../../session.dart';
import '../../deps.dart';
import '../../schemas.dart';
import '../../tool_errors.dart';
import 'approval.dart';

/// The filters a publish runs under. `authorize` mints them into the
/// operation's scope and `publish` sends them to the door, which compares the
/// two: read separately they drift, and the drift is a 409 only a second
/// human approval can clear.
typedef PublishFilters = ({
  bool approvedOnly,
  bool requireComplete,
  String incompleteMode,
});

final publishInputs = <String, Schema>{
  'approved_only': Schema.bool(
    description: 'Publish only source-approved keys. Defaults to false.',
  ),
  'require_complete': Schema.bool(
    description: 'Refuse to publish an incomplete snapshot. The server '
        'measures it. Defaults to true; only the human may lower it.',
  ),
  'incomplete_mode': EnumSchema.untitledSingleSelect(
    values: ['skip', 'source'],
    description: 'What an untranslated cell does: leave it out, or ship the '
        'source text. Defaults to the project mode in easyi18n.yaml.',
  ),
};

PublishFilters publishFilters(CallToolRequest request, Easyi18nConfig config) =>
    (
      approvedOnly: boolArg(request, 'approved_only') ?? false,
      requireComplete: boolArg(request, 'require_complete') ?? true,
      // Never omitted, unlike the CLI's (`push_command.dart`): the scope holds
      // `skip` or `source` and the door compares it against `incompleteMode?.
      // name`, so an omitted field is a null that never matches. Mode A owns
      // its files, so an untranslated cell stays out of them; anything else
      // gets the source text — the resolution `publishProject` makes from the
      // project's own mode, made explicit here so the human approves a value
      // instead of a default.
      incompleteMode: stringArg(request, 'incomplete_mode') ??
          (config.mode == 'a' ? 'skip' : 'source'),
    );

/// The scope `POST /v1/operations` stores for a publish. `expected_pending` is
/// the literal 0 the backend requires: the approval is for a finished fill.
Map<String, Object?> publishScope(String projectId, PublishFilters filters) => {
      'project_id': projectId,
      'approved_only': filters.approvedOnly,
      'require_complete': filters.requireComplete,
      'incomplete_mode': filters.incompleteMode,
      'expected_pending': 0,
    };

/// `publish` — freezes the live state into a new version and serves it. Core,
/// not an adapter: what it publishes is the project's remote state, which is
/// the same question in both families.
final publishTool = McpTool(
  Tool(
    name: 'publish',
    description: 'Freeze the current translations into a new version and '
        'serve it: this is what readers see. Call authorize {action: publish} '
        'first. With a key in EASYI18N_TOKEN, pass the operation_id it '
        'returns once the human approves; when it answers that none is '
        "needed, as it does for the human's easyi18n login, publish without "
        'one. The server refuses an incomplete snapshot unless the human '
        'lowers require_complete. Not undoable by itself; rollback goes '
        'through authorize again. A large publish runs as a server job: past '
        '45 s this returns state publishing with a publish_job_id; call '
        'publish {publish_job_id} to keep waiting.',
    annotations: ToolAnnotations(idempotentHint: false, openWorldHint: true),
    meta: Meta.fromMap({'anthropic/requiresUserInteraction': true}),
    inputSchema: toolSchema(
      properties: {
        'operation_id': Schema.string(
          description: 'The approved publish operation. Required unless '
              'authorize answered that none is needed.',
        ),
        'publish_job_id': Schema.string(
          description: 'Resume waiting on the publish job an earlier call '
              'returned. Sends nothing new to publish.',
        ),
        ...publishInputs,
        'skip_if_identical': Schema.bool(
          description: 'Answer with the current version instead of minting an '
              'identical one. Defaults to true.',
        ),
      },
    ),
  ),
  (request, deps) async {
    final operationId = switch (stringArg(request, 'operation_id')?.trim()) {
      null || '' => null,
      final id => id,
    };
    final jobId = switch (stringArg(request, 'publish_job_id')?.trim()) {
      null || '' => null,
      final id => id,
    };
    final started = deps.clock();
    final configPath = deps.configPathFor(stringArg(request, 'project_dir'));
    final config = Easyi18nConfig.load(File(configPath), logger: deps.logger);
    refuseUntrustedTarget(config.baseUrl, environment: deps.environment);
    // The login publishes as its human (decision 1 of #2579); a key needs
    // the operation (D17). A job id reads a publish already sent.
    if (jobId == null &&
        operationId == null &&
        !deps.usesLogin(config.baseUrl)) {
      return _unapproved();
    }
    final filters = publishFilters(request, config);
    return withProject(
      config: config,
      token: deps.requireToken(config.baseUrl, scope: 'publish'),
      logger: deps.logger,
      apiClientFactory: deps.apiClientFactory,
      body: (client, projectId) async {
        PublishJob job;
        try {
          job = jobId != null
              ? PublishJob(id: jobId, status: '', retryAfter: Duration.zero)
              : await client.publish(
                  projectId: projectId,
                  operationId: operationId,
                  approvedOnly: filters.approvedOnly,
                  requireComplete: filters.requireComplete,
                  incompleteMode: filters.incompleteMode,
                  skipIfIdentical:
                      boolArg(request, 'skip_if_identical') ?? true,
                );
          job = await PublishRunner.follow(client, projectId, job,
              until: started.add(_waitPerCall), now: deps.clock,
              wait: deps.sleep, stop: () => !deps.connected());
        } on ApiException catch (error) {
          // `follow` rereads a 5xx, so only the POST's reaches here.
          if (error.code == null && error.statusCode >= 500) {
            return _outcomeUnknown(error);
          }
          return _refused(client, error, operationId, filters);
        } on TransientCliException catch (error) {
          return _outcomeUnknown(error);
        }
        return switch (job) {
          PublishJob(:final outcome?) =>
            _published(outcome, jobId == null ? filters : null),
          PublishJob(error: ApiException(code: 'internal') && final error) =>
            _failed(job, error),
          PublishJob(:final error?) =>
            _refused(client, error, operationId, filters),
          _ => _publishing(job),
        };
      },
    );
  },
);

/// Under the 60 s Cursor gives a tool call, with room for the last read.
const _waitPerCall = Duration(seconds: 45);

/// A POST whose answer was lost, or came from a gateway and not the door: the
/// publish may have run, and a retryable error invites a second one.
CallToolResult _outcomeUnknown(CliException error) => toolError(
  [
    error.message,
    if (error is ApiException)
      'The publish may have gone through on the server.',
    'Call status before publishing again: a large publish can take minutes '
        'to show, and publishing again may mint a second version.',
  ].join('\n'),
  code: error.code ?? 'cli_error',
  statusCode: error is ApiException ? error.statusCode : null,
  extra: error.details,
);

/// The job outlived this call. Not an error: the agent calls again with the
/// id, as it does with authorize {operation_id}.
CallToolResult _publishing(PublishJob job) {
  if (job.status.isEmpty) {
    return toolError(
      'publish could not read job ${job.id} in time. Call publish '
      '{publish_job_id: ${job.id}} again; the job goes on on the server.',
      code: 'publish_read_timeout',
      retryable: true,
      extra: {'publish_job_id': job.id},
    );
  }
  return CallToolResult(
    content: [
      Content.text(
        text: 'publish: the server is still publishing (job ${job.id}, '
            '${job.progress}). Call publish {publish_job_id: ${job.id}} to '
            'keep waiting; do not publish again.',
      ),
    ],
    structuredContent: {
      'state': 'publishing',
      'publish_job_id': job.id,
      'status': job.status,
      'progress': job.progress.toJson(),
      'next': 'publish',
    },
  );
}

CallToolResult _failed(PublishJob job, ApiException error) => toolError(
  'Publish job ${job.id} failed on the server and minted no version: '
  '${error.message}\nPublish again; if the server answers that the '
  'operation is used, authorize {action: publish} again.',
  code: 'publish_failed',
  statusCode: error.statusCode,
  extra: {'publish_job_id': job.id},
);

/// A publish with no operation, refused here for a key or by the door for a
/// login it makes ask.
CallToolResult _unapproved({int? statusCode}) => toolError(
  'publish needs an approved operation: call '
  'authorize {action: publish}, give the human the approval_url, and '
  'publish with its operation_id once the state is approved.',
  code: 'authorization_required',
  statusCode: statusCode,
);

/// The door's refusal, in the vocabulary the agent acts on. Anything this
/// does not name keeps the API client's own code, so a 402 or a 500 still
/// reads as itself.
Future<CallToolResult> _refused(
  TranslationsApiClient client,
  ApiException error,
  String? operationId,
  PublishFilters filters,
) async {
  switch (error.code) {
    case 'fill_incomplete':
      return toolError(
        _incomplete(error.details, filters),
        code: 'fill_incomplete',
        statusCode: error.statusCode,
        extra: {
          for (final field in [
            'pending',
            'exhausted',
            'exhausted_total',
            'refused',
          ])
            field: error.details[field],
        },
      );
    case 'scope_changed':
      return toolError(
        'The publish filters changed since the human approved this operation '
        '(approved_only ${filters.approvedOnly}, require_complete '
        '${filters.requireComplete}, incomplete_mode '
        '${filters.incompleteMode}), or the operation approves a different '
        'action, such as a translate. Authorize {action: publish} again with '
        'the filters you mean to publish with.',
        code: 'scope_changed',
        statusCode: error.statusCode,
      );
    case 'authorization_required' ||
          'operation_not_approved' ||
          'operation_not_found' when operationId != null:
      return approvalRefused(client, error, operationId,
          action: 'publish', second: 'a second version');
    case 'authorization_required':
      return _unapproved(statusCode: error.statusCode);
    default:
      return errorFrom(error);
  }
}

/// The `fill_incomplete` text, from the fields the server counted and nothing
/// else. The door's `pending` also holds the cells a gate refused and, under
/// approved_only, the unapproved ones, while fill_status reads the local
/// catalog: a cause guessed here can send the agent to a poll that never
/// changes the answer.
String _incomplete(Map<String, Object?> details, PublishFilters filters) {
  int count(Object? value) => value is int ? value : 0;
  final refused = details['refused'];
  final gated = refused is Map
      ? count(refused['icu_total']) + count(refused['markup_total'])
      : 0;
  final exhausted = count(details['exhausted_total']);
  return [
    'The server refused to publish: the snapshot it would freeze is '
        'incomplete (see pending, exhausted and refused).',
    if (filters.approvedOnly)
      'Under approved_only a cell also needs its approval to count as '
          'complete.',
    if (gated > 0)
      '$gated cell(s) were refused by the ICU or markup gates; polling does '
          'not change them. Report them to the human.',
    if (exhausted > 0)
      '$exhausted pair(s) used up their fill attempts; polling does not '
          'change them. Report them to the human.',
    if (count(details['pending']) > 0)
      'Call fill_status and follow its next. If it says publish and this '
          'refusal comes back, do not publish again: report these counts and '
          'refusals to the human so they can review the snapshot.',
    "Publishing anyway is the human's call, and needs a new authorize "
        '{action: publish} with require_complete: false.',
  ].join(' ');
}

/// [filters] is null on a resumed job: this call did not send them.
CallToolResult _published(PublishOutcome outcome, PublishFilters? filters) {
  final refused = outcome.icuRejectedTotal + outcome.markupRejectedTotal;
  final gates = refused == 0
      ? ''
      : ', $refused cell(s) refused by the ICU or markup gates (see refused)';
  final limited = outcome.sdkLimitedLocales?.isNotEmpty ?? false;
  return CallToolResult(
    content: [
      Content.text(
        text: [
          if (outcome.unchanged)
            'publish: nothing changed; ${outcome.versionId} is still the '
                'served version.'
          else if (outcome.served == false)
            'publish: ${outcome.versionId} was published but is not served '
                '(see reason)$gates. Run pull to write the served version.'
          else
            'publish: ${outcome.versionId} is live '
                '(${outcome.keyCount} key(s))$gates. Run pull to write the '
                'files.',
          if (limited)
            'Some languages are over 32 MiB and an older SDK does not load '
                'them (see sdk_limited_locales).',
        ].join(' '),
      ),
    ],
    structuredContent: {
      'version_id': outcome.versionId,
      'key_count': outcome.keyCount,
      'unchanged': outcome.unchanged,
      'refused': {
        'icu': outcome.icuRejected,
        'icu_total': outcome.icuRejectedTotal,
        'markup': outcome.markupRejected,
        'markup_total': outcome.markupRejectedTotal,
      },
      // Only under the server-side gate is this a measurement: with
      // require_complete off nobody counted, and a 0 here would be a claim
      // this call never checked.
      'pending_at_publish': (filters?.requireComplete ?? false) ? 0 : null,
      'incomplete_mode': filters?.incompleteMode,
      ...outcome.jobJson,
      'next': 'pull',
    },
  );
}
