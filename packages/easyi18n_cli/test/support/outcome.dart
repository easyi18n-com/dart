/// What `Easyi18nCommandRunner.run` hands its caller: the code it returns, or
/// the error it throws instead. `run` answers a failure with a code in both
/// modes (#2974), so a throw has to fail the `expect` on that code rather
/// than end the test as an uncaught error.
Future<Object?> outcomeOf(Future<int?> run) =>
    run.then<Object?>((code) => code, onError: (Object error) => error);
