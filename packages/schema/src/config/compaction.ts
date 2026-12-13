export * as ConfigCompaction from "./compaction.js"

import { Schema } from "effect"
import { NonNegativeInt, optional, PositiveInt } from "../schema.js"

export class Keep extends Schema.Class<Keep>("Config.Compaction.Keep")({
  tokens: NonNegativeInt.pipe(optional),
}) {}

/** A share of the model's window such as "20%" or "12.5%", from 1% up to but not including 100%. */
export const Percent = Schema.String.check(Schema.isPattern(/^([1-9]\d?(\.\d+)?)%$/u)).annotate({
  identifier: "Config.Compaction.Percent",
})
export type Percent = typeof Percent.Type

export class Info extends Schema.Class<Info>("Config.Compaction")({
  auto: Schema.Boolean.pipe(optional),
  background: Schema.Boolean.pipe(optional).annotate({
    description:
      "Write the summary in the background as the session nears automatic compaction, so it does not wait for one (default: true). A summary that is never used still costs tokens.",
  }),
  keep: Keep.pipe(optional),
  buffer: Schema.Union([Percent, NonNegativeInt]).pipe(optional).annotate({
    description:
      'Room kept free below the model\'s context window before automatic compaction, as a share of the window from "1%" to "99%", such as "20%" to compact at 80% full. A token count is also accepted.',
  }),
  threshold: Schema.Union([Percent, PositiveInt]).pipe(optional).annotate({
    description:
      'The most context a conversation reaches before automatic compaction, as a token count such as 200000, which applies to every model alike, or a share of the model\'s context window from "1%" to "99%". It only makes compaction start earlier than `buffer` does.',
  }),
  price_cliff: Schema.Boolean.pipe(optional).annotate({
    description:
      "Compact before the conversation reaches the size past which the model charges more per token, such as 200k or 272k tokens on models with long-context pricing (default: true). Set to false to use the whole context window.",
  }),
}) {}
