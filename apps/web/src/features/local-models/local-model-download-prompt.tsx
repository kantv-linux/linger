import { LinkSquare02Icon } from "@hugeicons/core-free-icons";

import { Icon } from "@/components/ui/icon";
import { useT } from "@/i18n/use-translation";

import { localModelsMessages as m } from "./local-models.messages";

const REPO = "google/gemma-4-E4B-it-qat-q4_0-gguf";
const FILE = "gemma-4-E4B_q4_0-it.gguf";

/** The Q4_0 gemma4-e2b weights, and the China mirror of the same file. */
export const gemma4E2BDownloadUrl = `https://huggingface.co/${REPO}/resolve/main/${FILE}`;
export const gemma4E2BMirrorDownloadUrl = `https://hf-mirror.com/${REPO}/resolve/main/${FILE}`;

/**
 * The model page's download prompt for the local gemma4-e2b model. Models are
 * never bundled with the image, so a first run needs one fetched: this points
 * at the Q4_0 weights and at where the release tree's launcher picks a model
 * file up, including one of the user's own.
 */
export function LocalModelDownloadPrompt() {
  const t = useT();
  return (
    <section
      aria-label={t(m.localModelPromptRegion)}
      className="overflow-hidden rounded-2xl bg-card shadow-sm"
    >
      <div className="flex flex-col gap-2.5 px-4 py-4">
        <div className="flex min-w-0 flex-1 items-start gap-3">
          <div className="min-w-0 flex-1">
            <h2 className="text-sm font-medium text-foreground">
              {t(m.localModelPromptTitle)}
            </h2>
            <p className="mt-1 text-xs text-muted-foreground">
              {t(m.localModelPromptBody)}
            </p>
          </div>
        </div>
        <div className="flex flex-wrap gap-x-3 gap-y-1.5 text-xs">
          <PromptLink
            href={gemma4E2BDownloadUrl}
            label={t(m.localModelPromptDownload)}
          />
          <PromptLink
            href={gemma4E2BMirrorDownloadUrl}
            label={t(m.localModelPromptMirror)}
          />
        </div>
        <p className="text-xs text-muted-foreground">
          {t(m.localModelPromptPlacement)}
        </p>
        <p className="text-xs text-muted-foreground">
          {t(m.localModelPromptEndpoint)}
        </p>
      </div>
    </section>
  );
}

function PromptLink({ href, label }: { href: string; label: string }) {
  return (
    <a
      className="inline-flex items-center gap-1 font-medium text-muted-foreground transition-colors duration-150 hover:text-foreground focus-visible:rounded-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring motion-reduce:transition-none"
      href={href}
      rel="noopener noreferrer"
      target="_blank"
    >
      <span>{label}</span>
      <Icon className="shrink-0" icon={LinkSquare02Icon} size={13} />
    </a>
  );
}
