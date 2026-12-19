import 'dart:async';
import 'dart:io';

import 'api_client.dart';
import 'cli_output.dart' show retryableOf;
import 'exceptions.dart';
import 'logger.dart';
import 'push_runner.dart';

enum FillProgress { complete, retrying, timedOut, waiting, pending }

class PublishRunner {
  const PublishRunner();

  static const pollInterval = Duration(seconds: 5);
  static const pollTimeout = Duration(minutes: 10);
  static const maxFillRetries = 2;
  static const _push = PushRunner();

  // The command consumes the final poll for both completeness guards before publish.
  Future<PushResult> waitForFill(
    TranslationsApiClient client,
    String projectId,
    List<TranslateUnit> units,
    List<String> langs, {
    int? maxCreditsMc,
    required void Function(FillProgress, int, int) onProgress,
    required Future<void> Function(Duration) wait,
    required DateTime Function() now,
  }) async {
    final deadline = now().add(pollTimeout);
    var retriesLeft = maxFillRetries;
    var announced = false;
    while (true) {
      final poll = await _push.run(client, projectId, units, langs, dryRun: true);
      final pending = poll.unitsNeedingTranslation;
      if (pending == 0) {
        if (announced) onProgress(FillProgress.complete, pending, 0);
        return poll;
      }
      final timedOut = now().isAfter(deadline);
      // A priced poll means failed work; only a real re-ingestion can move it.
      if (poll.estimatedCredits > 0) {
        if (retriesLeft == 0 || timedOut) return poll;
        retriesLeft--;
        onProgress(FillProgress.retrying, pending, maxFillRetries - retriesLeft);
        await _push.run(
          client,
          projectId,
          units,
          langs,
          dryRun: false,
          maxCreditsMc: maxCreditsMc,
        );
      } else if (timedOut) {
        onProgress(FillProgress.timedOut, pending, 0);
        return poll;
      }
      if (!announced) {
        onProgress(FillProgress.waiting, pending, 0);
        announced = true;
      }
      onProgress(FillProgress.pending, pending, 0);
      await wait(pollInterval);
    }
  }

  Future<PublishOutcome> publish(
    TranslationsApiClient client,
    String projectId,
    CliLogger logger, {
    required bool approvedOnly,
    String? incompleteMode,
    String? requiredOutputFormat,
    required Future<void> Function(Duration) wait,
  }) async => settle(client, projectId, logger, wait: wait,
      await client.publish(
        projectId: projectId,
        approvedOnly: approvedOnly,
        incompleteMode: incompleteMode,
        requiredOutputFormat: requiredOutputFormat,
      ));

  /// Twice the 15 minutes decision 4 of #3214 gives the largest project.
  static const publishWait = Duration(minutes: 30);

  /// Follows [job] until it ends and returns its version; a refusal or a
  /// failure throws what its POST would have. Past [publishWait] or a Ctrl-C
  /// the job goes on, and the exception says so.
  Future<PublishOutcome> settle(TranslationsApiClient client, String projectId,
      CliLogger logger, PublishJob job,
      {required Future<void> Function(Duration) wait,
      Stream<void>? interrupts, DateTime Function() now = DateTime.now}) async {
    if (!job.ended) {
      logger.info('The server is publishing this as job ${job.id}; the job '
          'goes on if this command stops.');
      var shown = '';
      void show(PublishJob read) {
        final line = 'Publishing: ${read.progress}.';
        if (!read.ended && line != shown) logger.info(shown = line);
      }
      show(job);
      final stopped = Completer<void>();
      final signals = (interrupts ?? ProcessSignal.sigint.watch()).listen((_) {
        if (!stopped.isCompleted) stopped.complete();
      });
      try {
        job = await follow(client, projectId, job, until: now().add(publishWait),
            now: now, onRead: show, stop: () => stopped.isCompleted,
            stopped: stopped.future,
            wait: (d) => Future.any([wait(d), stopped.future]));
      } finally {
        await signals.cancel();
      }
      if (!job.ended) {
        throw CliException(
            'Stopped waiting for publish job ${job.id}'
            '${stopped.isCompleted ? '' : ' after ${publishWait.inMinutes} '
                'minutes'}. '
            'It goes on on the server; once it ends, `easyi18n pull` writes '
            'the version the server serves.',
            code: 'publish_pending', exitCode: stopped.isCompleted ? 130 : 1);
      }
    }
    if (job.error case final error?) throw error;
    return job.outcome!;
  }

  /// Reads [job] every Retry-After while a read still ends before [until],
  /// until it ends or [stop] says so. A read that fails is tried again on the
  /// next turn: the job goes on without this process, and only another POST
  /// could repeat it.
  static Future<PublishJob> follow(
      TranslationsApiClient client, String projectId, PublishJob job,
      {required DateTime until, required DateTime Function() now,
      required Future<void> Function(Duration) wait, required bool Function() stop,
      Future<void>? stopped, void Function(PublishJob)? onRead}) async {
    while (!job.ended && until.difference(now()) > job.retryAfter) {
      await wait(job.retryAfter);
      if (stop()) break;
      try {
        final read = client.publishJob(projectId, job.id);
        // With SIGINT watched a Ctrl-C kills nothing: a read that hangs ends.
        job = await (stopped == null
                ? read
                : Future.any([read, stopped.then((_) => job)]))
            .timeout(until.difference(now()));
        onRead?.call(job);
      } on TimeoutException {
        break;
      } on CliException catch (e) {
        if (!retryableOf(e)) rethrow;
      }
    }
    return job;
  }

  /// What a version that exists still needs said: another one is served, or
  /// an older SDK cannot load a language of it.
  static void warnJob(CliLogger logger, PublishOutcome outcome) {
    if (outcome.served == false) {
      logger.warn('Version ${outcome.versionId} is published but another '
          'version is served (served: false, reason: ${outcome.reason}).');
    }
    for (final l in outcome.sdkLimitedLocales ?? const []) {
      logger.warn('${l.locale}: its bundle is ${l.bytes} bytes, over 32 MiB; '
          '${l.minSdk == null ? 'no SDK loads it' : 'an SDK older than '
              '${l.minSdk} does not load it'}.');
    }
  }
}
