"use node";

import {
  Environment, InAppOwnershipType, NotificationTypeV2, RevocationType,
  SignedDataVerifier, Type, VerificationException, VerificationStatus,
  type JWSTransactionDecodedPayload,
} from "@apple/app-store-server-library";
import { ConvexError, v } from "convex/values";
import { internal } from "./_generated/api";
import { internalAction } from "./_generated/server";

function verifier() {
  const {
    APPLE_ENVIRONMENT: environment, APPLE_BUNDLE_ID: bundle,
    APPLE_ROOT_CERTIFICATES: roots, APPLE_APP_ID,
  } = process.env;
  const appId = environment === Environment.PRODUCTION ? Number(APPLE_APP_ID) : undefined;
  // Explicit allowlist. Apple's LocalTesting/Xcode modes skip signature checks.
  if ((environment !== Environment.PRODUCTION && environment !== Environment.SANDBOX) ||
      !bundle || !roots || (appId !== undefined && (!Number.isSafeInteger(appId) || appId <= 0))) {
    throw new ConvexError("store_unavailable");
  }
  return new SignedDataVerifier(
    roots.split(",").map(root => Buffer.from(root, "base64")), true, environment, bundle, appId,
  );
}

async function verify<T>(decode: Promise<T>): Promise<T> {
  try {
    return await decode;
  } catch (error) {
    if (error instanceof VerificationException && error.status !== VerificationStatus.RETRYABLE_VERIFICATION_FAILURE) {
      throw new ConvexError("invalid_transaction");
    }
    throw new ConvexError("store_unavailable");
  }
}

function purchase(transaction: JWSTransactionDecodedPayload) {
  const { transactionId, productId, appAccountToken, environment } = transaction;
  if (!transactionId || !productId || !appAccountToken ||
      (environment !== Environment.PRODUCTION && environment !== Environment.SANDBOX) ||
      transaction.type !== Type.CONSUMABLE || transaction.quantity !== 1 ||
      transaction.inAppOwnershipType !== InAppOwnershipType.PURCHASED) {
    throw new ConvexError("invalid_transaction");
  }
  return { transactionId, productId, token: appAccountToken.toLowerCase(), environment } as const;
}

function refund(transaction: JWSTransactionDecodedPayload, signedDate: number | undefined, reverse = false) {
  if (!signedDate) throw new ConvexError("invalid_refund");
  if (reverse) return { signedDate, percentage: 0 };
  const { revocationPercentage, revocationType } = transaction;
  if (revocationType === RevocationType.REFUND_PRORATED && !revocationPercentage) {
    throw new ConvexError("invalid_refund");
  }
  return { signedDate, percentage: revocationPercentage || 100_000 };
}

export const redeem = internalAction({
  args: { owner: v.string(), signedTransaction: v.string() },
  returns: v.object({ balance: v.number() }),
  handler: async (ctx, { owner, signedTransaction }): Promise<{ balance: number }> => {
    const tx = await verify(verifier().verifyAndDecodeTransaction(signedTransaction));
    const revoked = tx.revocationDate !== undefined || tx.revocationType !== undefined ||
      tx.revocationReason !== undefined || tx.revocationPercentage !== undefined;
    const balance = await ctx.runMutation(internal.credits.applyTransaction, {
      ...purchase(tx), owner, refund: revoked ? refund(tx, tx.signedDate) : undefined,
    });
    return { balance };
  },
});

export const notification = internalAction({
  args: { signedPayload: v.string() },
  returns: v.null(),
  handler: async (ctx, { signedPayload }) => {
    const verifierV2 = verifier();
    const { notificationType, data, signedDate } = await verify(verifierV2.verifyAndDecodeNotification(signedPayload));
    const reversed = notificationType === NotificationTypeV2.REFUND_REVERSED;
    if (!reversed && notificationType !== NotificationTypeV2.REFUND &&
        notificationType !== NotificationTypeV2.REVOKE) return null;
    if (!data?.signedTransactionInfo) throw new ConvexError("invalid_transaction");
    const tx = await verify(verifierV2.verifyAndDecodeTransaction(data.signedTransactionInfo));
    if (tx.type === Type.CONSUMABLE) {
      await ctx.runMutation(internal.credits.applyTransaction, {
        ...purchase(tx), refund: refund(tx, signedDate, reversed),
      });
    }
    return null;
  },
});
