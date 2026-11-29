import { writeFileSync } from 'node:fs';

export default class RoundTwoReporter {
  onTestRunEnd(modules, unhandled, reason) {
    const suites = modules.map(file => ({
      path: file.moduleId,
      errors: [file, ...file.children.allSuites()].flatMap(suite => [...suite.errors()].map(error => error.message)),
      tests: [...file.children.allTests()].map(test => ({
        title: test.name, state: test.result().state,
        hooks: Object.values(test.task.result?.hooks ?? {}),
        errors: (test.result().errors ?? []).map(({name, message, stack, stacks}) => ({
          name, message, stack, frames: (stacks ?? []).map(({file, line}) => ({file, line})),
        })),
      })),
    }));
    writeFileSync(process.env.ROUND2_REPORT, JSON.stringify({reason, unhandled: unhandled.length, suites}), {flag: 'wx'});
  }
}
