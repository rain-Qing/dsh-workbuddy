// Offline checks for the generated client bundle + optional live checks against the local credit proxy.
import assert from 'node:assert/strict'
import { readFile, access } from 'node:fs/promises'
import { fileURLToPath } from 'node:url'
import { dirname, resolve } from 'node:path'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const read = (p) => readFile(resolve(root, p), 'utf8')

// --- package wiring -------------------------------------------------------
const pkg = JSON.parse(await read('package.json'))
assert.equal(pkg.name, 'dsh-workbuddy-credits')
assert.equal(pkg.exports['./client'], './lib/client.js')
assert.equal(pkg.dsh.bundle.patch, './cordis.patch.yml')
assert.equal(pkg.dsh.client.platform, 'web')
await access(resolve(root, 'lib/client.js'))
await access(resolve(root, 'index.js'))
await access(resolve(root, 'cordis.patch.yml'))

// --- client bundle registers through window.__ModuleLoader__ --------------
const code = await read('lib/client.js')
let registration
const fakeWindow = {
  __ModuleLoader__: {
    load(reg) { registration = reg },
  },
}
new Function('window', code)(fakeWindow)

assert.ok(registration, 'bundle must call window.__ModuleLoader__.load')
assert.equal(registration.id, 'dsh-workbuddy-credits')
assert.equal(typeof registration.factory, 'function')

const required = []
const fakeReact = {
  createElement: (...args) => args,
  Fragment: Symbol('Fragment'),
  useState: (initial) => [typeof initial === 'function' ? initial() : initial, () => {}],
  useEffect: () => {},
}
const mod = registration.factory((name) => {
  required.push(name)
  if (name === 'react') return fakeReact
  throw new Error(`unexpected require(${name})`)
})

assert.deepEqual(mod.inject, ['slots'])
assert.equal(typeof mod.apply, 'function')

const registered = []
const ctx = {
  slots: {
    inject(name, fn) {
      assert.equal(typeof fn, 'function')
      fn()
    },
    register(opts, component) {
      registered.push({ opts, component })
      return () => {}
    },
  },
}
mod.apply(ctx)
assert.equal(registered.length, 2)
const byId = Object.fromEntries(registered.map((r) => [r.opts.id, r]))

assert.equal(byId['workbuddy-turn-credits'].opts.name, 'conversation.chat.turnTail')
assert.equal(byId['workbuddy-turn-credits'].opts.order, 10)
assert.equal(typeof byId['workbuddy-turn-credits'].component, 'function')

assert.equal(byId['workbuddy-header-credits'].opts.name, 'conversation.session.header.utilities')
assert.equal(byId['workbuddy-header-credits'].opts.order, -6)
assert.equal(typeof byId['workbuddy-header-credits'].component, 'function')

// Only the shared React runtime is requested from the host module table.
assert.ok(required.every((n) => n === 'react'), `unexpected requires: ${required.join(', ')}`)
// The bundle must not ship its own React copy.
assert.ok(!code.includes('react.production'), 'bundle must treat react as external')

console.log('[ok] package wiring and client bundle registration')

// --- optional live checks against the local proxy -------------------------
const ORIGIN = process.env.WB_CREDIT_PROXY_ORIGIN || 'http://127.0.0.1:7864'
try {
  const statusRes = await fetch(`${ORIGIN}/credits/status`, { signal: AbortSignal.timeout(3000) })
  assert.equal(statusRes.status, 200)
  const status = await statusRes.json()
  assert.equal(status.ok, true)
  assert.equal(typeof status.remaining, 'number')
  assert.ok(Array.isArray(status.accounts))
  assert.ok(status.accounts.length >= 1)
  assert.equal(typeof status.accounts[0].credits, 'number')
  assert.equal(typeof status.todayCredits, 'number')

  const reqRes = await fetch(`${ORIGIN}/credits/requests?since=0&until=${Date.now()}`, { signal: AbortSignal.timeout(3000) })
  assert.equal(reqRes.status, 200)
  const reqs = await reqRes.json()
  assert.equal(typeof reqs.count, 'number')
  assert.equal(typeof reqs.credits, 'number')
  assert.ok(Array.isArray(reqs.requests))
  console.log(`[ok] live proxy: remaining=${status.remaining}, today=${status.todayCredits}, recorded=${reqs.count}`)
} catch (error) {
  console.log(`[skip] live proxy check (${ORIGIN} unavailable: ${error.message})`)
}
