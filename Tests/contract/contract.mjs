// SPDX-License-Identifier: Apache-2.0
//
// The front door as AnythingLLM sees it (plan §12, O4): through openai-node
// 4.95.1, the exact version AnythingLLM pins. Driven by
// Tests/MLXBarTests/ContractTests.swift against a front door with a fake
// optiq behind it.
//
//   node contract.mjs <baseURL> <good model id> <erroring model id>
//
// Prints one JSON line with what it saw, and exits 0 only if every check
// passed.

import OpenAI from "openai";

const [baseURL, goodModel, badModel] = process.argv.slice(2);
const client = new OpenAI({ baseURL, apiKey: "not-needed", maxRetries: 0, timeout: 60_000 });
const result = { checks: {}, failures: [] };

function check(name, ok, detail) {
  result.checks[name] = ok;
  if (!ok) result.failures.push(`${name}: ${detail ?? ""}`);
}

try {
  // The model list, as AnythingLLM's model picker reads it.
  const models = [];
  for await (const m of client.models.list()) models.push(m);
  const good = models.find((m) => m.id === goodModel);
  check("models.list includes the model", !!good, JSON.stringify(models));
  check("max_model_len is a number", typeof good?.max_model_len === "number", JSON.stringify(good));
  check("object is model", good?.object === "model", JSON.stringify(good));

  // A streamed chat.
  const stream = await client.chat.completions.create({
    model: goodModel,
    stream: true,
    stream_options: { include_usage: true },
    messages: [{ role: "user", content: "Say hello." }],
  });
  let text = "";
  let reasoning = "";
  let usage = null;
  let finish = null;
  for await (const chunk of stream) {
    const choice = chunk.choices?.[0];
    if (choice?.delta?.content) text += choice.delta.content;
    if (choice?.delta?.reasoning_content) reasoning += choice.delta.reasoning_content;
    if (choice?.finish_reason) finish = choice.finish_reason;
    if (chunk.usage) usage = chunk.usage;
  }
  result.streamed = text;
  check("stream text", text === "Hello from the fake", JSON.stringify(text));
  check("stream reasoning_content", reasoning === "Thinking.", JSON.stringify(reasoning));
  check("stream finish_reason", finish === "stop", String(finish));
  check("stream usage", usage?.total_tokens === 11, JSON.stringify(usage));

  // Not streamed.
  const whole = await client.chat.completions.create({
    model: goodModel,
    messages: [{ role: "user", content: "Say hello." }],
  });
  check("non-stream text", whole.choices?.[0]?.message?.content === "Hello from the fake",
        JSON.stringify(whole));

  // An error after the first chunk must surface as a thrown error, not as a
  // short answer.
  let thrown = null;
  let partial = "";
  try {
    const bad = await client.chat.completions.create({
      model: badModel,
      stream: true,
      messages: [{ role: "user", content: "Say hello." }],
    });
    for await (const chunk of bad) partial += chunk.choices?.[0]?.delta?.content ?? "";
  } catch (e) {
    thrown = e;
  }
  result.inStreamError = thrown ? { name: thrown.constructor?.name, message: thrown.message } : null;
  check("in-stream error is thrown", thrown !== null, `stream ended normally with ${JSON.stringify(partial)}`);
  check("in-stream error is an APIError", thrown instanceof OpenAI.APIError, String(thrown));

  // An unknown model is a 404 APIError before anything streams.
  let notFound = null;
  try {
    await client.chat.completions.create({ model: "nobody/nothing", stream: true, messages: [{ role: "user", content: "x" }] });
  } catch (e) {
    notFound = e;
  }
  check("unknown model is a 404", notFound?.status === 404, String(notFound));
} catch (e) {
  result.failures.push(`unexpected: ${e?.stack ?? e}`);
}

console.log(JSON.stringify(result));
process.exit(result.failures.length === 0 ? 0 : 1);
