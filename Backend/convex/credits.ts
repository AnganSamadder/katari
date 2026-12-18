import { defineTable } from "convex/server";
import { ConvexError, v } from "convex/values";
import { internalMutation, internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";

const store = v.union(v.literal("Production"), v.literal("Sandbox"));
const scope = { owner: v.string(), environment: v.union(store, v.literal("Pilot")) };
const entry = { key: v.string(), amount: v.number() };

export const creditTables = {
  creditAccounts: defineTable({
    ...scope,
    // A refund after spending creates debt. Only positive net credits are spendable.
    net: v.number(),
    granted: v.number(),
  }).index("by_owner_environment", ["owner", "environment"]),
  creditHolds: defineTable({
    ...scope,
    ...entry,
    charged: v.optional(v.number()), // absent while reserved, zero when released
  }).index("by_owner_environment_key", ["owner", "environment", "key"]),
  creditGrants: defineTable({ ...scope, ...entry })
    .index("by_owner_environment_key", ["owner", "environment", "key"]),
  creditPurchases: defineTable({
    environment: store,
    transactionId: v.string(),
    productId: v.string(),
    token: v.string(),
    credits: v.number(),
    // A signed refund can arrive before the buyer submits the original purchase.
    owner: v.optional(v.string()),
    refunded: v.number(),
    notificationDate: v.optional(v.number()),
  }).index("by_environment_transaction", ["environment", "transactionId"]),
};

function environment(): "Production" | "Sandbox" | "Pilot" {
  const name = process.env.APPLE_ENVIRONMENT;
  if (!name) return "Pilot";
  if (name === "Production" || name === "Sandbox") return name;
  throw new ConvexError("invalid_store_configuration");
}

export function appAccountToken(owner: string): string {
  if (!/^[a-f0-9]{64}$/.test(owner)) throw new ConvexError("invalid_owner");
  // UUIDv8 with 122 bits of the server's SHA-256 digest.
  const variant = ((parseInt(owner[16], 16) & 3) | 8).toString(16);
  return [owner.slice(0, 8), owner.slice(8, 12), "8" + owner.slice(13, 16),
    variant + owner.slice(17, 20), owner.slice(20, 32)].join("-");
}

function products() {
  const config = JSON.parse(process.env.APPLE_CREDIT_PRODUCTS || "{}");
  const retired = JSON.parse(process.env.APPLE_RETIRED_CREDIT_PRODUCTS || "[]");
  if (!config || typeof config !== "object" || Array.isArray(config) || !Array.isArray(retired) ||
      retired.some(id => typeof id !== "string" || !Object.hasOwn(config, id))) {
    throw new ConvexError("invalid_store_configuration");
  }
  return Object.entries(config).map(([productId, credits]) => {
    if (!productId || typeof credits !== "number" || !Number.isSafeInteger(credits) || credits <= 0) {
      throw new ConvexError("invalid_store_configuration");
    }
    return { productId, credits, ...(retired.includes(productId) && { retired: true }) };
  });
}

function wallet(ctx: QueryCtx, owner: string) {
  return ctx.db.query("creditAccounts").withIndex("by_owner_environment", q =>
    q.eq("owner", owner).eq("environment", environment())).unique();
}

export async function balance(ctx: QueryCtx, owner: string): Promise<number> {
  return Math.max(0, (await wallet(ctx, owner))?.net ?? 0);
}

export const account = internalQuery({
  args: { owner: v.string() },
  returns: v.object({
    balance: v.number(), appAccountToken: v.string(),
    products: v.array(v.object({ productId: v.string(), credits: v.number(), retired: v.optional(v.boolean()) })),
  }),
  handler: async (ctx, { owner }) => ({
    balance: await balance(ctx, owner),
    appAccountToken: appAccountToken(owner),
    products: environment() === "Pilot" || !process.env.APPLE_BUNDLE_ID ||
      !process.env.APPLE_ROOT_CERTIFICATES ||
      (environment() === "Production" && !process.env.APPLE_APP_ID) ? [] : products(),
  }),
});

async function adjust(ctx: MutationCtx, owner: string, delta: number, grant = false) {
  const current = await wallet(ctx, owner);
  const net = (current?.net ?? 0) + delta;
  const granted = (current?.granted ?? 0) + (grant ? delta : 0);
  if (!Number.isSafeInteger(net)) throw new ConvexError("invalid_balance");
  if (grant) {
    const cap = Number(process.env.TEST_CREDIT_CAP);
    if (environment() === "Production" || !Number.isSafeInteger(cap) || granted > cap) {
      throw new ConvexError("grant_limit");
    }
  }
  if (current) await ctx.db.patch(current._id, { net, granted });
  else await ctx.db.insert("creditAccounts", { owner, environment: environment(), net, granted });
  return Math.max(0, net);
}

function validateEntry(key: string, amount: number) {
  if (!key || !Number.isSafeInteger(amount) || amount <= 0) throw new ConvexError("invalid_credit_entry");
}

export const grant = internalMutation({
  args: { owner: v.string(), ...entry },
  returns: v.number(),
  handler: async (ctx, { owner, key, amount }) => {
    appAccountToken(owner);
    validateEntry(key, amount);
    const previous = await ctx.db.query("creditGrants").withIndex("by_owner_environment_key", q =>
      q.eq("owner", owner).eq("environment", environment()).eq("key", key)).unique();
    if (previous) {
      if (previous.amount !== amount) throw new ConvexError("grant_conflict");
      return balance(ctx, owner);
    }
    const available = await adjust(ctx, owner, amount, true);
    await ctx.db.insert("creditGrants", { owner, environment: environment(), key, amount });
    return available;
  },
});

function reservation(ctx: QueryCtx, owner: string, key: string) {
  return ctx.db.query("creditHolds").withIndex("by_owner_environment_key", q =>
    q.eq("owner", owner).eq("environment", environment()).eq("key", key)).unique();
}

export async function hold(ctx: MutationCtx, owner: string, key: string, amount: number): Promise<void> {
  validateEntry(key, amount);
  const prior = await reservation(ctx, owner, key);
  if (prior) {
    if (prior.amount !== amount || prior.charged !== undefined) throw new ConvexError("hold_conflict");
    return;
  }
  const current = await wallet(ctx, owner);
  if (!current || current.net < amount) throw new ConvexError("insufficient_credits");
  await ctx.db.patch(current._id, { net: current.net - amount });
  await ctx.db.insert("creditHolds", { owner, environment: environment(), key, amount });
}

export async function settle(ctx: MutationCtx, owner: string, key: string, actual?: number): Promise<void> {
  const prior = await reservation(ctx, owner, key);
  if (!prior) throw new ConvexError("missing_hold");
  const charged = actual ?? prior.amount;
  if (!Number.isSafeInteger(charged) || charged < 0 || charged > prior.amount) {
    throw new ConvexError("invalid_charge");
  }
  if (prior.charged !== undefined) {
    if (prior.charged !== charged) throw new ConvexError("hold_conflict");
    return;
  }
  if (charged < prior.amount) await adjust(ctx, owner, prior.amount - charged);
  await ctx.db.patch(prior._id, { charged });
}

export function release(ctx: MutationCtx, owner: string, key: string) {
  return settle(ctx, owner, key, 0);
}

// The Node action supplies only verified StoreKit fields. All value and ownership
// changes, including a refund racing the first redemption, commit together.
export const applyTransaction = internalMutation({
  args: {
    environment: store, transactionId: v.string(), productId: v.string(), token: v.string(),
    owner: v.optional(v.string()),
    refund: v.optional(v.object({ signedDate: v.number(), percentage: v.number() })),
  },
  returns: v.number(),
  handler: async (ctx, { environment: storeName, transactionId, productId, token, owner, refund }) => {
    if (storeName !== environment() || !transactionId || !token || (!owner && !refund)) {
      throw new ConvexError("invalid_transaction");
    }
    if (owner !== undefined && appAccountToken(owner) !== token) throw new ConvexError("wrong_account");
    const prior = await ctx.db.query("creditPurchases").withIndex("by_environment_transaction", q =>
      q.eq("environment", storeName).eq("transactionId", transactionId)).unique();
    if (prior && (prior.productId !== productId || prior.token !== token ||
        (prior.owner && owner && owner !== prior.owner))) throw new ConvexError("transaction_conflict");

    // Keep the original award even if the catalog changes or a pack is retired.
    const credits = prior?.credits ?? products().find(p => p.productId === productId)?.credits;
    if (!credits) throw new ConvexError("unknown_product");
    let refunded = prior?.refunded ?? 0;
    let notificationDate = prior?.notificationDate;
    if (refund) {
      const { signedDate, percentage } = refund;
      if (!Number.isSafeInteger(signedDate) || signedDate <= 0 ||
          !Number.isSafeInteger(percentage) || percentage < 0 || percentage > 100_000) {
        throw new ConvexError("invalid_refund");
      }
      // Apple expresses 100% in milliunits. Round up only the revoked share.
      if (!notificationDate || signedDate > notificationDate) {
        notificationDate = signedDate;
        refunded = Number((BigInt(credits) * BigInt(percentage) + 99_999n) / 100_000n);
      }
    }
    const buyer = prior?.owner ?? owner;
    const before = prior?.owner ? credits - prior.refunded : 0;
    const delta = buyer ? credits - refunded - before : 0;
    const state = { owner: buyer, refunded, notificationDate };
    if (prior) {
      if (buyer !== prior.owner || notificationDate !== prior.notificationDate) {
        await ctx.db.patch(prior._id, state);
      }
    } else {
      await ctx.db.insert("creditPurchases", {
        environment: storeName, transactionId, productId, token, credits, ...state,
      });
    }
    if (!buyer) return 0;
    return delta ? adjust(ctx, buyer, delta) : balance(ctx, buyer);
  },
});
