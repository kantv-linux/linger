import type { TeamHubClient } from "@/features/teamhub/teamhub-client";

import {
  desktopLocalAccount,
  trySilentDesktopLocalSignIn,
} from "./desktop-local-account";

export const LOOPBACK_RECOVERY_COOLDOWN_MS = 30_000;

let loopbackSignInInFlight: Promise<boolean> | null = null;
let loopbackSignInCooldownUntil = 0;

/**
 * Signs the browser on this computer in as the owner of the local installation
 * without the owner's password: TeamHub grants a Session to a request that
 * resolves to this machine's loopback as this server's Web UI. A deployment
 * that is not a local installation answers 404, and the cooldown keeps that
 * refusal from being retried on every expired session.
 */
export function trySilentLoopbackSignIn(
  client: TeamHubClient,
): Promise<boolean> {
  if (Date.now() < loopbackSignInCooldownUntil) {
    return Promise.resolve(false);
  }
  if (loopbackSignInInFlight) {
    return loopbackSignInInFlight;
  }
  const attempt = (async () => {
    try {
      await client.api.POST("/v0/local/loopback-session");
      return true;
    } catch {
      loopbackSignInCooldownUntil = Date.now() + LOOPBACK_RECOVERY_COOLDOWN_MS;
      return false;
    } finally {
      loopbackSignInInFlight = null;
    }
  })();
  loopbackSignInInFlight = attempt;
  return attempt;
}

/**
 * The silent sign-in for the machine's owner. A desktop window signs in with the
 * account file its installer wrote and honors that sign-in's sign-out marker;
 * a plain browser has no such file, so this computer's loopback grants the
 * Session instead. The desktop path does not fall back to the loopback one, so
 * signing out of the desktop app stays signed out.
 */
export async function trySilentLocalSignIn(
  client: TeamHubClient,
): Promise<boolean> {
  if (desktopLocalAccount()) {
    return trySilentDesktopLocalSignIn();
  }
  return trySilentLoopbackSignIn(client);
}

export function resetLocalSignInStateForTest(): void {
  loopbackSignInInFlight = null;
  loopbackSignInCooldownUntil = 0;
}
