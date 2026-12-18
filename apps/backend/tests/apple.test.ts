// @vitest-environment node
import { X509Certificate } from "node:crypto";
import { rootCertificates } from "node:tls";
import { SignedDataVerifier } from "@apple/app-store-server-library";
import { convexTest } from "convex-test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import { appAccountToken } from "../convex/credits";
import schema from "../convex/schema";

const modules = import.meta.glob("../convex/**/*.{ts,js}");
const owner = "ab".repeat(32);
const request = { owner, signedTransaction: "invalid" };
const pack = {
  productId: "pack", transactionId: "123", type: "Consumable", quantity: 1,
  environment: "Sandbox", bundleId: "app.test", inAppOwnershipType: "PURCHASED",
  appAccountToken: appAccountToken(owner).toUpperCase(),
};

beforeEach(() => {
  vi.stubEnv("APPLE_BUNDLE_ID", "app.test");
  vi.stubEnv("APPLE_ENVIRONMENT", "Sandbox");
  vi.stubEnv("APPLE_APP_ID", undefined);
  vi.stubEnv("APPLE_CREDIT_PRODUCTS", '{"pack":10}');
  // A well-formed test root allows the real verifier to run without an Apple purchase.
  vi.stubEnv("APPLE_ROOT_CERTIFICATES", new X509Certificate(rootCertificates[0]).raw.toString("base64"));
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

test("the Apple verifier rejects unsigned transactions and notifications before a write", async () => {
  const t = convexTest(schema, modules);
  await expect(t.action(internal.apple.redeem, request)).rejects.toThrow("invalid_transaction");
  await expect(t.action(internal.apple.notification, { signedPayload: "invalid" })).rejects.toThrow("invalid_transaction");
  expect(await t.query(internal.credits.account, { owner })).toEqual({
    appAccountToken: appAccountToken(owner), products: [{ productId: "pack", credits: 10 }], balance: 0,
  });
});

test("missing production ID, unconfigured and local StoreKit environments fail closed", async () => {
  const t = convexTest(schema, modules);
  for (const environment of ["Production", "Xcode", "LocalTesting", undefined]) {
    vi.stubEnv("APPLE_ENVIRONMENT", environment);
    await expect(t.action(internal.apple.redeem, request)).rejects.toThrow("store_unavailable");
  }
  expect((await t.query(internal.credits.account, { owner })).products).toEqual([]);
});

test("verified purchases require one owned, catalogued consumable bound to the buyer", async () => {
  const t = convexTest(schema, modules);
  const decode = vi.spyOn(SignedDataVerifier.prototype, "verifyAndDecodeTransaction");
  for (const invalid of [
    { type: "Non-Consumable" }, { quantity: 2 }, { inAppOwnershipType: "FAMILY_SHARED" },
    { appAccountToken: undefined }, { appAccountToken: appAccountToken("cd".repeat(32)) },
    { productId: "different" }, { environment: "Production" },
  ]) {
    decode.mockResolvedValueOnce({ ...pack, ...invalid });
    await expect(t.action(internal.apple.redeem, request)).rejects.toThrow();
  }
  expect((await t.query(internal.credits.account, { owner })).balance).toBe(0);
  decode.mockResolvedValue(pack);
  expect(await t.action(internal.apple.redeem, request)).toEqual({ balance: 10 });
  expect(await t.action(internal.apple.redeem, request)).toEqual({ balance: 10 });
});

test("revoked device purchases cannot award credits even with an older receipt", async () => {
  const t = convexTest(schema, modules);
  vi.spyOn(SignedDataVerifier.prototype, "verifyAndDecodeTransaction")
    .mockResolvedValueOnce({ ...pack, signedDate: 2, revocationDate: 1 })
    .mockResolvedValueOnce(pack);
  expect(await t.action(internal.apple.redeem, request)).toEqual({ balance: 0 });
  expect(await t.action(internal.apple.redeem, request)).toEqual({ balance: 0 });
});

test("both layers of a refund are verified, then only the newest signed result applies", async () => {
  const t = convexTest(schema, modules);
  const envelope = vi.spyOn(SignedDataVerifier.prototype, "verifyAndDecodeNotification");
  const notify = (notificationType: string, signedDate: number) => {
    envelope.mockResolvedValueOnce({ notificationType, signedDate, data: { signedTransactionInfo: "nested" } });
    return t.action(internal.apple.notification, { signedPayload: "outer" });
  };
  await expect(notify("REFUND", 1)).rejects.toThrow("invalid_transaction");
  const decode = vi.spyOn(SignedDataVerifier.prototype, "verifyAndDecodeTransaction").mockResolvedValue(pack);
  expect(await t.action(internal.apple.redeem, request)).toEqual({ balance: 10 });
  decode.mockResolvedValueOnce({ ...pack, revocationPercentage: 40_000, revocationType: "REFUND_PRORATED" });
  await notify("REFUND", 2);
  expect(decode).toHaveBeenCalledWith("nested");
  expect((await t.query(internal.credits.account, { owner })).balance).toBe(6);
  await notify("REFUND_REVERSED", 3);
  await notify("REFUND", 2);
  expect((await t.query(internal.credits.account, { owner })).balance).toBe(10);
});
