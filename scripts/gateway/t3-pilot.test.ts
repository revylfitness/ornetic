import * as NodeCrypto from "@effect/platform-node/NodeCrypto";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as Stream from "effect/Stream";
import { FetchHttpClient } from "effect/http";
import { expect, it } from "@effect/vitest";
import { createServer, request as httpRequest } from "node:http";
import { UsageLimitSourceId } from "@t3tools/contracts";
import * as Secrets from "@t3tools/secret-provider-core/server/SecretResolver";
import * as Policy from "../background/BackgroundPolicy.ts";
import * as Settings from "../serverSettings.ts";
import * as Sources from "./UsageLimitSources.ts";

it("one usage read returns the four fresh, correctly attributed trial accounts", async () => {
  const port = Number(process.env.ORNETIC_TEST_PORT);
  if (!Number.isInteger(port) || port < 1024 || port > 65535 || port === 8317) throw new Error("fixture port required");
  const expected = { "c1.json": 12, "c2.json": 24, "c3.json": 36, "o1.json": 23 };
  // The T3 service starts and reads the existing address before ownership changes. Its
  // saved URL, source ID, label and key stay identical when the fixture switches owners.
  let candidate = false, discoveries = 0;
  const front = createServer((req, res) => {
    if (req.headers.authorization !== "Bearer fixture-management" || !req.url?.startsWith("/v0/management/")) {
      res.writeHead(403).end(); return;
    }
    if (!candidate) {
      res.writeHead(200, { "content-type":"application/json" }).end(JSON.stringify({files:[]}));
      return;
    }
    if (req.url === "/v0/management/auth-files") discoveries++;
    const forward = httpRequest({host:"127.0.0.1",port,method:req.method,path:req.url,agent:false,
      headers:{authorization:req.headers.authorization,"content-type":"application/json"}}, response => {
      res.writeHead(response.statusCode ?? 502, {"content-type":"application/json"}); response.pipe(res);
    });
    forward.on("error", () => res.writeHead(502).end()); req.pipe(forward);
  });
  await new Promise<void>((resolve, reject) => {
    front.once("error",reject); front.listen(0,"127.0.0.1",resolve);
  });
  try {
    const address=front.address();
    if (typeof address !== "object" || !address || address.port === 8317) throw new Error("fixture address required");
    const base="http://127.0.0.1:"+address.port;
    const id=UsageLimitSourceId.make("existing-hub");
    await Effect.runPromise(Effect.scoped(Effect.gen(function* () {
      const service=yield* Sources.make;
      // make() already schedules a read. Wait for its published result. Issuing a
      // second baseline refresh here can queue the startup read across the handoff.
      yield* service.streamChanges.pipe(Stream.filter(rows=>rows.some(s=>s.id===id)),Stream.take(1),Stream.runDrain);
      expect((yield* service.current)[0]?.accounts).toHaveLength(0);
      candidate=true;
      const started=Date.now();
      yield* service.refresh;
      const [source]=yield* service.current;
      expect(source?.id).toBe(id); expect(source?.label).toBe("Existing hub");
      expect(source?.origin).toBe(base); expect(discoveries).toBe(1); expect(source?.error).toBeUndefined();
      const accounts=source!.accounts;
      expect(accounts.map(a => a.id).sort()).toEqual(Object.keys(expected).sort());
      for (const account of accounts) {
        expect(account.usageLimits.unavailable).toBeUndefined();
        expect(Date.parse(account.usageLimits.checkedAt)).toBeGreaterThanOrEqual(started);
        expect(account.usageLimits.windows.map(w => w.usedPercent)).toContain(expected[account.id as keyof typeof expected]);
      }
      expect(discoveries).toBe(1);
    })).pipe(Effect.provide([
      Settings.layerTest({usageLimitSources:{[id]:{kind:"cliproxy",url:base,label:"Existing hub",managementKey:"fixture-management",enabled:true}}}),
      Layer.mock(Policy.BackgroundPolicy)({shouldRunScopeWork:()=>Effect.succeed(false)}),
      Layer.succeed(Secrets.SecretResolver,{label:p=>Effect.succeed(p),read:refs=>Effect.succeed(refs.map(()=>undefined)),invalidate:()=>Effect.void}),
      FetchHttpClient.layer,NodeCrypto.layer,
    ])));
  } finally {
    front.closeAllConnections(); await new Promise<void>(resolve => front.close(()=>resolve()));
  }
});
