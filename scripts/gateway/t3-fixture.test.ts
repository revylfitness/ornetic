import * as NodeCrypto from "@effect/platform-node/NodeCrypto";
import * as Effect from "effect/Effect";
import { FetchHttpClient } from "effect/http";
import { expect, it } from "@effect/vitest";
import { makeCliproxyApi } from "./cliproxyApi.ts";

it("reads this generation of the real Swift worker without losing healthy peers", async () => {
  const port = Number(process.env.ORNETIC_TEST_PORT);
  if (!(port > 1023 && port < 65536 && port !== 8317)) throw new Error("Requires an isolated test worker");
  const config = { url: "http://127.0.0.1:" + port, managementKey:"fixture-management" };
  await Effect.runPromise(Effect.gen(function* () {
    const api = yield* makeCliproxyApi;
    const rows = yield* api.readAccounts(config);
    expect(rows).toHaveLength(6);
    const one = (id: string) => rows.find(r => r.id === id)!;
    expect(one("c1.json").usageLimits.windows.map(w => w.usedPercent)).toContain(14);
    expect(one("c2.json").usageLimits.unavailable).toBeTruthy();
    expect(one("c3.json").models).toContain("claude-opus-5-5");
    expect(one("c3.json").usageLimits.windows.map(w => w.usedPercent)).toContain(14);
    expect(one("o1.json").usageLimits.windows.map(w => w.usedPercent)).toContain(23);
    expect(one("g1.json").models).toBeUndefined();
    expect(one("g1.json").usageLimits.windows.map(w => w.usedPercent)).toContain(40);
    expect(one("a1.json").usageLimits.windows.map(w => w.usedPercent)).toContain(25);
    const refused = yield* Effect.flip(api.readAccounts({ ...config, managementKey:"fixture-model" }));
    expect(refused.detail).toContain("401");
  }).pipe(Effect.provide(FetchHttpClient.layer),Effect.provide(NodeCrypto.layer)));
});
