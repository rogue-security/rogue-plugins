#!/usr/bin/env node
// Stands in for rogue-hook: records each call in $FAKE_LOG and answers from $FAKE_RULES ({ "<Event>": reply }).
// A reply of { "__exit": n } exits n, { "__raw": "text" } prints text; a rule only fires when its "__match" is in the payload.
import { appendFileSync, readFileSync } from "node:fs"

let input = ""
process.stdin.on("data", (chunk) => (input += chunk))
process.stdin.on("end", () => {
  const [family, event] = process.argv.slice(2)
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => key.startsWith("ROGUE_")))
  appendFileSync(process.env.FAKE_LOG, JSON.stringify({ family, event, env, self: process.argv[1], payload: JSON.parse(input) }) + "\n")
  let rules = {}
  try {
    rules = JSON.parse(readFileSync(process.env.FAKE_RULES, "utf8"))
  } catch {}
  const rule = [].concat(rules[event] ?? []).find((r) => !r.__match || input.includes(r.__match))
  if (rule?.__exit !== undefined) process.exit(rule.__exit)
  if (rule?.__raw !== undefined) return process.stdout.write(rule.__raw)
  const { __match, ...reply } = rule ?? {}
  process.stdout.write(JSON.stringify(reply))
})
