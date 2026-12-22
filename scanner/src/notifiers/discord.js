import { BaseNotifier } from './base.js';

const EMBEDS_PER_MESSAGE = 10;
const MAX_ATTEMPTS = 4;

function smallestPositiveCheckpoint(notificationDays) {
  const positive = (notificationDays ?? []).filter((day) => day > 0).sort((a, b) => a - b);
  return positive.length > 0 ? positive[0] : Number.POSITIVE_INFINITY;
}

function colorFor(daysRemaining, smallestPositiveDay) {
  if (daysRemaining <= 0) return 0xff0000; // red: expiry day or overdue
  if (daysRemaining <= smallestPositiveDay) return 0xffa500; // orange: closest upcoming checkpoint
  return 0xffff00; // yellow: earlier checkpoints
}

function titleFor(daysRemaining) {
  if (daysRemaining < 0) return `Service account key expired ${Math.abs(daysRemaining)} day(s) ago`;
  if (daysRemaining === 0) return 'Service account key expires today';
  return `Service account key expires in ${daysRemaining} day(s)`;
}

function buildEmbed(key, smallestPositiveDay) {
  return {
    title: titleFor(key.daysRemaining),
    description: `${key.projectId} — ${key.serviceAccountEmail}`,
    color: colorFor(key.daysRemaining, smallestPositiveDay),
    fields: [
      { name: 'Key ID', value: key.keyId, inline: true },
      { name: 'Expires At (UTC)', value: key.expiresAt.toISOString(), inline: true },
    ],
    timestamp: key.expiresAt.toISOString(),
  };
}

function clip(text, limit = 1000) {
  const value = String(text ?? '');
  return value.length > limit ? `${value.slice(0, limit - 3)}...` : value;
}

// Execution report sent on every dispatch: scan scope, checkpoint hits, errors.
// Channels with report_always receive this even when findings are empty.
function buildSummaryEmbed(metadata) {
  const scannedProjects = Array.isArray(metadata?.scannedProjects) ? metadata.scannedProjects : [];
  const scannedFolders = Array.isArray(metadata?.scannedFolders) ? metadata.scannedFolders : [];
  const excludedProjects = Array.isArray(metadata?.excludedProjects) ? metadata.excludedProjects : [];
  const findingsCount = Number(metadata?.findingsCount ?? 0);

  return {
    title: 'Service account key expiry scan report',
    description:
      findingsCount > 0
        ? `${findingsCount} key(s) at notification checkpoints.`
        : 'No service account keys are near expiration at the configured checkpoints.',
    color: findingsCount > 0 ? 0x00b0f0 : 0x2ecc71,
    fields: [
      { name: 'Projects scanned', value: String(metadata?.projectsScanned ?? scannedProjects.length), inline: true },
      { name: 'Keys at checkpoints', value: String(findingsCount), inline: true },
      { name: 'Scan errors', value: String(metadata?.errorCount ?? 0), inline: true },
      { name: 'Checkpoints (days)', value: clip((metadata?.notificationDays ?? []).join(', ') || 'none'), inline: true },
      { name: 'Folders traversed', value: clip(scannedFolders.length > 0 ? scannedFolders.join(', ') : 'none') },
      { name: 'Projects scanned (list)', value: clip(scannedProjects.length > 0 ? scannedProjects.join(', ') : 'none') },
      { name: 'Excluded projects', value: clip(excludedProjects.length > 0 ? excludedProjects.join(', ') : 'none') },
    ],
  };
}

export class DiscordNotifier extends BaseNotifier {
  constructor() {
    super('discord');
    const webhookUrl = process.env.DISCORD_WEBHOOK_URL;
    if (!webhookUrl) {
      throw new Error('DISCORD_WEBHOOK_URL is not set for enabled channel "discord".');
    }
    this.webhookUrl = webhookUrl;
  }

  async send(findings, metadata) {
    // Always deliver the execution summary; findings embeds follow when present.
    await this.postMessage({ embeds: [buildSummaryEmbed(metadata)] });

    if (!Array.isArray(findings) || findings.length === 0) {
      return;
    }

    const smallestPositiveDay = smallestPositiveCheckpoint(metadata?.notificationDays);
    const embeds = findings.map((key) => buildEmbed(key, smallestPositiveDay));

    for (let index = 0; index < embeds.length; index += EMBEDS_PER_MESSAGE) {
      await this.postMessage({ embeds: embeds.slice(index, index + EMBEDS_PER_MESSAGE) });
    }
  }

  async postMessage(payload) {
    let lastStatus = 0;
    for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt += 1) {
      const response = await fetch(this.webhookUrl, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
      });

      if (response.ok) return;

      lastStatus = response.status;
      const retryable = response.status === 429 || response.status >= 500;
      if (!retryable || attempt === MAX_ATTEMPTS - 1) break;

      const retryAfterMs = Number(response.headers.get('retry-after') ?? 0) * 1000;
      const backoffMs = 500 * 2 ** attempt;
      await new Promise((resolve) => setTimeout(resolve, Math.max(retryAfterMs, backoffMs)));
    }
    // Error text intentionally omits the webhook URL.
    throw new Error(`Discord webhook delivery failed with HTTP status ${lastStatus}.`);
  }
}
