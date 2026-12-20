// Host only the plugin's workflow primitives. The board owns provider connections,
// permissions and persistence. Only the bundled loop is executable here.
import { readFileSync } from 'node:fs'
import { createInterface } from 'node:readline'
import { join } from 'node:path'

const lines = createInterface({ input: process.stdin })
const send = value => process.stdout.write(JSON.stringify(value) + '\n')
const pending = new Map()
let sequence = 0

function agent(prompt, { label, phase, schema }) {
  const id = ++sequence
  return new Promise(resolve => {
    pending.set(id, resolve)
    send({ id, label, phase, schema, prompt })
  })
}

const parallel = tasks => Promise.all(tasks.map(task => task()))
const pipeline = (items, ...stages) => parallel(items.map((item, i) => async () => {
  let result = item
  for (const stage of stages) result = await stage(result, item, i)
  return result
}))

async function start(args) {
  const path = join(args.pluginRoot, 'skills', 'converge', 'loop.js')
  const body = readFileSync(path, 'utf8').replace(/^export const meta/m, 'const meta')
  const workflow = new Function('args', 'agent', 'parallel', 'pipeline', 'log', 'phase',
    '"use strict"; return (async () => {' + body + '})()')
  args.hostScope = (scope, areas) => send({ scope, areas })
  const result = await workflow(args, agent, parallel, pipeline, () => {}, () => {})
  send({ result })
  lines.close()
  process.stdin.unref()
}

lines.once('line', first => {
  lines.on('line', line => {
    const { id, answer } = JSON.parse(line)
    pending.get(id)(answer)
    pending.delete(id)
  })
  start(JSON.parse(first)).catch(error => {
    send({ error: error.message })
    process.exitCode = 1
    lines.close()
    process.stdin.unref()
  })
})
