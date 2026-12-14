import { convexTest } from "convex-test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import { appAccountToken, balance, hold, release, settle } from "../convex/credits";
import schema from "../convex/schema";

const modules = import.meta.glob("../convex/**/*.{ts,js}");
const owner = "ab".repeat(32);
const other = "cd".repeat(32);
const grant = { owner, key: "trial", amount: 10 };
const purchase = {
  owner, token: appAccountToken(owner), productId: "pack", transactionId: "100", environment: "Sandbox",
} as const;

beforeEach(() => {
  vi.stubEnv("APPLE_ENVIRONMENT", "Sandbox");
  vi.stubEnv("APPLE_CREDIT_PRODUCTS", '{"pack":10}');
  vi.stubEnv("TEST_CREDIT_CAP", "10");
});

afterEach(() => vi.unstubAllEnvs());

test("grants require opt-in and enforce a lifetime cap despite spending or retries", async () => {
  const t = convexTest(schema, modules);
  vi.stubEnv("TEST_CREDIT_CAP", undefined);
  await expect(t.mutation(internal.credits.grant, grant)).rejects.toThrow("grant_limit");
  vi.stubEnv("TEST_CREDIT_CAP", "10");
  expect(await t.mutation(internal.credits.grant, grant)).toBe(10);
  expect(await t.mutation(internal.credits.grant, grant)).toBe(10);
  await expect(t.mutation(internal.credits.grant, { ...grant, amount: 5 })).rejects.toThrow("grant_conflict");
  await t.mutation(ctx => hold(ctx, owner, "book", 10));
  await t.mutation(ctx => settle(ctx, owner, "book"));
  await expect(t.mutation(internal.credits.grant, { ...grant, key: "again" })).rejects.toThrow("grant_limit");
  expect(await t.mutation(internal.credits.grant, { ...grant, owner: other })).toBe(10);
  vi.stubEnv("APPLE_ENVIRONMENT", "Production");
  await expect(t.mutation(internal.credits.grant, grant)).rejects.toThrow("grant_limit");
  expect(await t.query(ctx => balance(ctx, other))).toBe(0);
});

test("reservations consume available credits once and settle to a final bounded charge", async () => {
  const t = convexTest(schema, modules);
  await t.mutation(internal.credits.grant, grant);
  const reserve = (amount: number) => t.mutation(ctx => hold(ctx, owner, "book", amount));
  for (const amount of [0, -1, 0.5, Number.MAX_SAFE_INTEGER + 1]) {
    await expect(reserve(amount)).rejects.toThrow("invalid_credit_entry");
  }
  await reserve(8);
  await reserve(8);
  await expect(reserve(7)).rejects.toThrow("hold_conflict");
  expect(await t.query(ctx => balance(ctx, owner))).toBe(2);
  await expect(t.mutation(ctx => hold(ctx, owner, "book2", 3))).rejects.toThrow("insufficient_credits");
  await expect(t.mutation(ctx => release(ctx, other, "book"))).rejects.toThrow("missing_hold");
  for (const actual of [9, -1, 1.1]) {
    await expect(t.mutation(ctx => settle(ctx, owner, "book", actual))).rejects.toThrow("invalid_charge");
  }
  await t.mutation(ctx => settle(ctx, owner, "book", 6));
  await t.mutation(ctx => settle(ctx, owner, "book", 6));
  await expect(t.mutation(ctx => release(ctx, owner, "book"))).rejects.toThrow("hold_conflict");
  await expect(reserve(8)).rejects.toThrow("hold_conflict");
  expect(await t.query(ctx => balance(ctx, owner))).toBe(4);
});

test("competing holds cannot overspend, and cancellation releases the winner only once", async () => {
  const t = convexTest(schema, modules);
  await t.mutation(internal.credits.grant, grant);
  const keys = ["a", "b"];
  const attempts = await Promise.allSettled(keys.map(key => t.mutation(ctx => hold(ctx, owner, key, 7))));
  expect(attempts.map(result => result.status).sort()).toEqual(["fulfilled", "rejected"]);
  const winner = keys[attempts.findIndex(result => result.status === "fulfilled")];
  await t.mutation(ctx => release(ctx, owner, winner));
  await t.mutation(ctx => release(ctx, owner, winner));
  expect(await t.query(ctx => balance(ctx, owner))).toBe(10);
});

test("a delayed first delivery can redeem a retired pack without offering it for sale", async () => {
  const t = convexTest(schema, modules);
  vi.stubEnv("APPLE_BUNDLE_ID", "test.katari");
  vi.stubEnv("APPLE_ROOT_CERTIFICATES", "test");
  vi.stubEnv("APPLE_RETIRED_CREDIT_PRODUCTS", '["pack"]');
  expect((await t.query(internal.credits.account, { owner })).products)
    .toEqual([{ productId: "pack", credits: 10, retired: true }]);
  expect(await t.mutation(internal.credits.applyTransaction, purchase)).toBe(10);
});

test("a purchase is bound to one buyer, product, environment and original award", async () => {
  const t = convexTest(schema, modules);
  const apply = internal.credits.applyTransaction;
  await expect(t.mutation(apply, { ...purchase, owner: other })).rejects.toThrow("wrong_account");
  await expect(t.mutation(apply, { ...purchase, productId: "other" })).rejects.toThrow("unknown_product");
  await expect(t.mutation(apply, { ...purchase, environment: "Production" })).rejects.toThrow("invalid_transaction");
  expect(await t.mutation(apply, purchase)).toBe(10);
  vi.stubEnv("APPLE_CREDIT_PRODUCTS", '{"pack":20}');
  expect(await t.mutation(apply, purchase)).toBe(10);
  await expect(t.mutation(apply, { ...purchase, token: appAccountToken(other), owner: other }))
    .rejects.toThrow("transaction_conflict");
  await expect(t.mutation(apply, { ...purchase, productId: "other" })).rejects.toThrow("transaction_conflict");
  expect(await t.query(ctx => balance(ctx, other))).toBe(0);
});

test("a refund before redemption survives replay, and only a newer reversal reinstates credits", async () => {
  const t = convexTest(schema, modules);
  const apply = internal.credits.applyTransaction;
  const update = (signedDate: number, percentage: number) =>
    t.mutation(apply, { ...purchase, owner: undefined, refund: { signedDate, percentage } });
  await update(5, 100_000);
  expect(await t.mutation(apply, purchase)).toBe(0);
  await update(5, 100_000);
  expect(await update(6, 0)).toBe(10);
  expect(await update(5, 100_000)).toBe(10);
  expect(await update(7, 25_000)).toBe(7);
  expect(await t.mutation(apply, purchase)).toBe(7);
  expect(await update(8, 0)).toBe(10);
});

test("a post-spend refund creates debt that survives a hold release and offsets the next purchase", async () => {
  const t = convexTest(schema, modules);
  await t.mutation(internal.credits.applyTransaction, purchase);
  await t.mutation(ctx => hold(ctx, owner, "book", 6));
  await t.mutation(ctx => settle(ctx, owner, "book"));
  await t.mutation(ctx => hold(ctx, owner, "other", 4));
  vi.stubEnv("APPLE_CREDIT_PRODUCTS", "{}");
  await t.mutation(internal.credits.applyTransaction, {
    ...purchase, owner: undefined, refund: { signedDate: 5, percentage: 100_000 },
  });
  await t.mutation(ctx => release(ctx, owner, "other"));
  expect(await t.query(ctx => balance(ctx, owner))).toBe(0);
  await expect(t.mutation(ctx => hold(ctx, owner, "new", 1))).rejects.toThrow("insufficient_credits");
  vi.stubEnv("APPLE_CREDIT_PRODUCTS", '{"pack":10}');
  expect(await t.mutation(internal.credits.applyTransaction, { ...purchase, transactionId: "101" })).toBe(4);
});
