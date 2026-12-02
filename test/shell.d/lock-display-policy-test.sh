#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

run_node_test <<'JS'
const fs = require('fs')
const vm = require('vm')
const service = fs.readFileSync(path.join(root, 'shell/plugins/lock/Service.qml'), 'utf8')
const property = service.match(/^  readonly property bool blankLockedDisplay: \{\n([\s\S]*?)^  \}/m)
assert(property, 'the lock has a display blanking policy')
const resolvePolicy = (shell) => vm.runInNewContext(`(function () { ${property[1]} })()`, { shell })

assert(resolvePolicy(null), 'blank by default before configuration is loaded')
assert(resolvePolicy({ shellConfig: { idle: {} } }), 'blank by default with existing user configuration')
assert(resolvePolicy({ shellConfig: { idle: { blankLockedDisplay: true } } }), 'honor explicit display blanking')
assert(!resolvePolicy({ shellConfig: { idle: { blankLockedDisplay: false } } }), 'honor the keep-display-on setting')

let restarts = 0, stops = 0
const state = {
  blankLockedDisplay: false,
  idleBlankTimer: { idleMs: 5000, restart() { restarts++ }, stop() { stops++ } },
  blankProcess: { running: false },
  pauseFingerprint() {},
  root: {}
}
for (const name of ['armBlankTimer', 'runBlank']) {
  const match = service.match(new RegExp('^  function ' + name + '\\([^\\n]*\\{\\n([\\s\\S]*?)^  \\}', 'm'))
  assert(match, 'find ' + name)
  vm.runInNewContext(match[0] + '\n' + name + '()', state)
  assert(!state.blankProcess.running && restarts === 0, 'disabled display blanking skips an already scheduled request')
  if (name === 'armBlankTimer') assert(stops === 1, 'disabling display blanking stops the timer')
  state.blankLockedDisplay = true
  vm.runInNewContext(match[0] + '\n' + name + '()', state)
  if (name === 'armBlankTimer') {
    assert(restarts === 1, 'default policy still arms the timer')
    restarts = 0
  } else {
    assert(state.blankProcess.running, 'default policy still blanks the display')
  }
  state.blankLockedDisplay = false
}
JS
