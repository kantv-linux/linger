import { useEffect, useId, useState } from "react";

import { Button } from "@/components/ui/button";
import { cn } from "@/lib/cn";
import { useT } from "@/i18n/use-translation";

import { localModelsMessages as m } from "./local-models.messages";
import type { ModelSourceSwitcher } from "./model-source-panel";

/** What this computer can run, as the machine-side host reports it. */
interface LocalModelHostInfo {
  cpu_budget: { ok: boolean; reason?: string };
  cpu_model: string;
  cores: number;
  gpus: string[];
  memory: string;
  recorded_model?: string;
  recorded_model_available?: boolean;
}

/** The model source the machine-side host names after it serves a .gguf. */
interface LocalModelServed {
  model_id: string;
  model_source: Parameters<ModelSourceSwitcher["request"]>[0];
}

const inputClassName =
  "h-10 w-full min-w-0 rounded-xl border border-transparent bg-muted/50 px-3.5 text-sm text-foreground transition-[background-color,border-color,box-shadow] duration-150 placeholder:text-muted-foreground/55 hover:bg-muted/75 focus:border-foreground/15 focus:bg-card focus:shadow-sm focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 motion-reduce:transition-none";

/**
 * The Local model tab's entry for a .gguf already on this computer: name the
 * file, and the machine-side host starts the bundled llama-server on it and the
 * Computer's Agents are switched to it. Nothing is uploaded.
 */
export function LocalModelFileEntry({
  disabled = false,
  switcher,
}: {
  disabled?: boolean;
  switcher: ModelSourceSwitcher;
}) {
  const t = useT();
  const ids = useId();
  const [path, setPath] = useState("");
  const [enableGpu, setEnableGpu] = useState(false);
  const [host, setHost] = useState<LocalModelHostInfo | null>(null);
  const [hostFailed, setHostFailed] = useState(false);
  const [starting, setStarting] = useState(false);
  const [error, setError] = useState<string | undefined>();
  const [serving, setServing] = useState<string | undefined>();

  useEffect(() => {
    let cancelled = false;
    void fetchLocalModelHost()
      .then((info) => {
        if (!cancelled) setHost(info);
      })
      .catch(() => {
        if (!cancelled) setHostFailed(true);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  const trimmedPath = path.trim();
  const looksLikeModel = /\.gguf$/i.test(trimmedPath);
  const blocked = host ? host.cpu_budget.ok === false && !enableGpu : false;
  const blockedReason = blocked ? host?.cpu_budget.reason : undefined;
  const currentModel = host?.recorded_model_available
    ? host.recorded_model
    : undefined;

  function submit(event: React.FormEvent) {
    event.preventDefault();
    void serve();
  }

  async function serve() {
    if (!looksLikeModel || blocked || starting || switcher.pending) return;
    setStarting(true);
    setError(undefined);
    setServing(undefined);
    try {
      const served = await serveLocalModel(trimmedPath, enableGpu);
      setServing(served.model_id);
      // Wire the model source here so the user never fills the BYOK form.
      switcher.request(served.model_source);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setStarting(false);
    }
  }

  return (
    <form className="space-y-2" onSubmit={submit}>
      <label
        className="block text-xs font-medium text-foreground"
        htmlFor={`${ids}-path`}
      >
        {t(m.localModelFileTitle)}
      </label>
      {currentModel ? (
        <p className="text-xs text-muted-foreground" role="status">
          {t(m.localModelFileServing, { model: currentModel })}
        </p>
      ) : null}
      <div className="flex flex-wrap items-center gap-2">
        <input
          autoComplete="off"
          className={cn(inputClassName, "min-w-52 flex-1 font-mono text-xs")}
          disabled={disabled || starting}
          id={`${ids}-path`}
          onChange={(event) => setPath(event.target.value)}
          placeholder={t(m.localModelFilePathPlaceholder)}
          spellCheck={false}
          value={path}
        />
        <Button
          className="rounded-xl px-4"
          disabled={disabled || !looksLikeModel || blocked || starting}
          loading={starting || switcher.pending?.mode === "byok"}
          size="default"
          tone="primary"
          type="submit"
        >
          {currentModel ? t(m.switchModel) : t(m.localModelFileUse)}
        </Button>
      </div>
      {trimmedPath && !looksLikeModel ? (
        <p className="text-xs text-destructive">
          {t(m.localModelFileInvalidPath)}
        </p>
      ) : null}
      <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
        <label
          className="inline-flex cursor-pointer items-center gap-2 text-xs text-muted-foreground"
          htmlFor={`${ids}-gpu`}
        >
          <input
            checked={enableGpu}
            className="size-3.5 accent-foreground"
            disabled={disabled || starting}
            id={`${ids}-gpu`}
            onChange={(event) => setEnableGpu(event.target.checked)}
            type="checkbox"
          />
          {t(m.localModelFileGpu)}
        </label>
        <p className="text-xs text-muted-foreground">
          {t(m.localModelFileGpuHint)}
        </p>
      </div>
      {host ? (
        <p className="text-xs text-muted-foreground">
          {host.gpus.length > 0
            ? t(m.localModelFileHost, {
                cpu: host.cpu_model,
                count: host.cores,
                gpus: host.gpus.join(", "),
                memory: host.memory,
              })
            : t(m.localModelFileHostNoGpu, {
                cpu: host.cpu_model,
                count: host.cores,
                memory: host.memory,
              })}
        </p>
      ) : hostFailed ? (
        <p className="text-xs text-muted-foreground">
          {t(m.localModelFileHostUnavailable)}
        </p>
      ) : null}
      {blockedReason ? (
        <p className="text-xs text-destructive">
          {t(m.localModelFileTooSlow, { reason: blockedReason })}
        </p>
      ) : null}
      {starting ? (
        <p className="text-xs text-muted-foreground" role="status">
          {t(m.localModelFileStarting)}
        </p>
      ) : null}
      {error ? (
        <p className="text-xs text-destructive" role="alert">
          {error}
        </p>
      ) : null}
      {serving ? (
        <p className="text-xs text-foreground" role="status">
          {t(m.localModelFileServing, { model: serving })}
        </p>
      ) : null}
    </form>
  );
}

async function fetchLocalModelHost(): Promise<LocalModelHostInfo> {
  const response = await fetch("/api/local-model/host", {
    headers: { "x-linger-local-model": "1" },
  });
  if (!response.ok) throw new Error(`host probe failed (${response.status})`);
  return (await response.json()) as LocalModelHostInfo;
}

async function serveLocalModel(
  ggufPath: string,
  enableGpu: boolean,
): Promise<LocalModelServed> {
  const response = await fetch("/api/local-model/serve", {
    body: JSON.stringify({ enable_gpu: enableGpu, gguf_path: ggufPath }),
    headers: {
      "content-type": "application/json",
      "x-linger-local-model": "1",
    },
    method: "POST",
  });
  const body = (await response.json()) as
    | LocalModelServed
    | { ok: false; error: string };
  if (!response.ok || "error" in body) {
    const message =
      "error" in body ? body.error : `serve failed (${response.status})`;
    throw new Error(message);
  }
  return body;
}
