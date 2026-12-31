import test from "node:test";
import assert from "node:assert/strict";
import worker from "../src/index.js";

test("GET and POST /v1/relay-pool return empty list by default and serve D1 / env relay pool", async () => {
  const emptyResp = await worker.fetch(
    new Request("https://openuu.1kb.ren/v1/relay-pool", { method: "GET" }),
    {},
    {}
  );
  assert.equal(emptyResp.status, 200);
  const emptyBody = await emptyResp.json();
  assert.equal(emptyBody.ok, true);
  assert.deepEqual(emptyBody.relays, []);

  const postResp = await worker.fetch(
    new Request("https://openuu.1kb.ren/v1/relay-pool/claim", { method: "POST" }),
    {
      OPENUU_RELAY_POOL_JSON: JSON.stringify([
        { url: "http://203.0.113.10", region: "test-1", label: "Test IP", auth_token: "tok-a" },
        "http://203.0.113.10",
      ]),
    },
    {}
  );
  assert.equal(postResp.status, 200);
  const postBody = await postResp.json();
  assert.equal(postBody.relays.length, 1);
  assert.equal(postBody.relays[0].url, "http://203.0.113.10");
  assert.equal(postBody.relays[0].auth_token, "tok-a");
});
