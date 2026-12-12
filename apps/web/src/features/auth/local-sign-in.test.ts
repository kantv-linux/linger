// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { TeamHubClient } from "@/features/teamhub/teamhub-client";

import {
  resetDesktopLocalSignInStateForTest,
  type DesktopLocalAccount,
} from "./desktop-local-account";
import {
  LOOPBACK_RECOVERY_COOLDOWN_MS,
  resetLocalSignInStateForTest,
  trySilentLocalSignIn,
  trySilentLoopbackSignIn,
} from "./local-sign-in";

function fakeClient(outcome: "ok" | "error"): {
  client: TeamHubClient;
  post: ReturnType<typeof vi.fn>;
} {
  const post = vi.fn(async () => {
    if (outcome === "error") throw new Error("refused");
    return { data: undefined };
  });
  return { client: { api: { POST: post } } as unknown as TeamHubClient, post };
}

function setDesktopLocalAccount(account?: DesktopLocalAccount) {
  (
    window as { lingerDesktop?: { localAccount?: DesktopLocalAccount } }
  ).lingerDesktop = account ? { localAccount: account } : undefined;
}

beforeEach(() => {
  resetLocalSignInStateForTest();
  resetDesktopLocalSignInStateForTest();
  setDesktopLocalAccount(undefined);
});

afterEach(() => {
  resetLocalSignInStateForTest();
  resetDesktopLocalSignInStateForTest();
  setDesktopLocalAccount(undefined);
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe("loopback silent sign-in", () => {
  it("signs in when TeamHub grants the loopback Session", async () => {
    const { client, post } = fakeClient("ok");
    expect(await trySilentLoopbackSignIn(client)).toBe(true);
    expect(post).toHaveBeenCalledWith("/v0/local/loopback-session");
  });

  it("reports failure and backs off after a refusal", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(1_000_000);
    const { client, post } = fakeClient("error");
    expect(await trySilentLoopbackSignIn(client)).toBe(false);
    expect(post).toHaveBeenCalledTimes(1);

    expect(await trySilentLoopbackSignIn(client)).toBe(false);
    expect(post).toHaveBeenCalledTimes(1);

    vi.setSystemTime(1_000_000 + LOOPBACK_RECOVERY_COOLDOWN_MS + 1);
    expect(await trySilentLoopbackSignIn(client)).toBe(false);
    expect(post).toHaveBeenCalledTimes(2);
  });

  it("shares one attempt between concurrent callers", async () => {
    const { client, post } = fakeClient("ok");
    const results = await Promise.all([
      trySilentLoopbackSignIn(client),
      trySilentLoopbackSignIn(client),
      trySilentLoopbackSignIn(client),
    ]);
    expect(results).toEqual([true, true, true]);
    expect(post).toHaveBeenCalledTimes(1);
  });
});

describe("trySilentLocalSignIn", () => {
  it("uses the desktop account file in a desktop window, without the loopback grant", async () => {
    const account: DesktopLocalAccount = {
      available: vi.fn(async () => true),
      signIn: vi.fn(async () => ({ ok: true as const })),
    };
    setDesktopLocalAccount(account);
    const { client, post } = fakeClient("ok");

    expect(await trySilentLocalSignIn(client)).toBe(true);
    expect(account.signIn).toHaveBeenCalledOnce();
    expect(post).not.toHaveBeenCalled();
  });

  it("does not fall back to the loopback grant when the desktop sign-in is signed out", async () => {
    const account: DesktopLocalAccount = {
      available: vi.fn(async () => true),
      signIn: vi.fn(async () => ({ ok: true as const })),
    };
    setDesktopLocalAccount(account);
    const { client, post } = fakeClient("ok");
    const { markDesktopLocalAccountSignedOut } =
      await import("./desktop-local-account");
    markDesktopLocalAccountSignedOut();

    expect(await trySilentLocalSignIn(client)).toBe(false);
    expect(post).not.toHaveBeenCalled();
  });

  it("uses the loopback grant in a plain browser", async () => {
    const { client, post } = fakeClient("ok");
    expect(await trySilentLocalSignIn(client)).toBe(true);
    expect(post).toHaveBeenCalledWith("/v0/local/loopback-session");
  });
});
