import { scanProjects } from './scanner.js';
import { createNotifiers } from './notifiers/registry.js';

function parseCsv(name, fallback = '') {
  const raw = (process.env[name] ?? fallback).trim();
  if (!raw) return [];
  return raw
    .split(',')
    .map((entry) => entry.trim())
    .filter((entry) => entry.length > 0);
}

function parseIntEnv(name, fallback) {
  const value = Number.parseInt(process.env[name] ?? String(fallback), 10);
  return Number.isFinite(value) && value > 0 ? value : fallback;
}

function fatal(message) {
  console.error(JSON.stringify({ level: 'fatal', message }));
  process.exit(1);
}

function loadConfig() {
  const targetFolderIds = parseCsv('TARGET_FOLDER_IDS');
  const targetProjectIds = parseCsv('TARGET_PROJECT_IDS');
  const excludeProjectIds = parseCsv('EXCLUDE_PROJECT_IDS');
  const notificationDays = parseCsv('NOTIFICATION_DAYS', '10,5,2').map((day) => Number.parseInt(day, 10));
  const enabledChannels = parseCsv('ENABLED_CHANNELS', 'discord');
  const alwaysReportChannels = parseCsv('ALWAYS_REPORT_CHANNELS');
  const webhookStorageMode = process.env.WEBHOOK_STORAGE_MODE ?? 'secret_manager';

  if (targetFolderIds.length === 0 && targetProjectIds.length === 0) {
    fatal('Invalid config: at least one of TARGET_FOLDER_IDS or TARGET_PROJECT_IDS must be non-empty.');
  }
  if (notificationDays.length === 0 || notificationDays.some((day) => !Number.isInteger(day))) {
    fatal('Invalid config: NOTIFICATION_DAYS must be a non-empty CSV of integers.');
  }
  if (enabledChannels.length === 0) {
    fatal('Invalid config: ENABLED_CHANNELS must contain at least one channel.');
  }
  const unknownAlwaysReport = alwaysReportChannels.filter(
    (channel) => !enabledChannels.includes(channel)
  );
  if (unknownAlwaysReport.length > 0) {
    fatal(`Invalid config: ALWAYS_REPORT_CHANNELS lists channel(s) that are not enabled: ${unknownAlwaysReport.join(', ')}.`);
  }

  return {
    targetFolderIds,
    targetProjectIds,
    excludeProjectIds,
    notificationDays,
    enabledChannels,
    alwaysReportChannels,
    maxConcurrency: parseIntEnv('MAX_CONCURRENCY', 8),
    webhookStorageMode,
  };
}

let notifiers;
let config;
try {
  config = loadConfig();
  notifiers = createNotifiers(config.enabledChannels);
} catch (error) {
  fatal(error.message);
}

const { findings, projectsScanned, scannedProjects, errors } = await scanProjects(config);

// Every dispatched notifier receives the same scan metadata, so channels opted
// into report_always can summarize scope and outcomes even with zero findings.
const metadata = {
  notificationDays: config.notificationDays,
  webhookStorageMode: config.webhookStorageMode,
  scannedFolders: config.targetFolderIds,
  scannedProjects,
  excludedProjects: config.excludeProjectIds,
  projectsScanned,
  errorCount: errors.length,
  findingsCount: findings.length,
};

// Dispatch rules: channels with findings always send; channels opted into
// report_always also send when findings are empty (execution report); the
// remaining channels are skipped silently.
const tasks = notifiers.map((notifier) => ({
  notifier,
  shouldSend:
    findings.length > 0 || config.alwaysReportChannels.includes(notifier.name),
}));

const dispatched = tasks.filter((task) => task.shouldSend);
const outcomes = await Promise.allSettled(
  dispatched.map((task) => task.notifier.send(findings, metadata))
);

let outcomeIndex = 0;
const notifierResults = tasks.map((task) => {
  if (!task.shouldSend) {
    return { channel: task.notifier.name, status: 'skipped' };
  }
  const outcome = outcomes[outcomeIndex];
  outcomeIndex += 1;
  return {
    channel: task.notifier.name,
    status: outcome.status === 'fulfilled' ? 'ok' : 'failed',
    ...(outcome.status === 'rejected'
      ? { error: String(outcome.reason?.message ?? outcome.reason) }
      : {}),
  };
});

for (const result of notifierResults) {
  if (result.status === 'failed') {
    console.error(
      JSON.stringify({ level: 'error', message: `Channel "${result.channel}" dispatch failed: ${result.error}` })
    );
  }
}

const failedCount = notifierResults.filter((result) => result.status === 'failed').length;
const exitCode = dispatched.length > 0 && failedCount === dispatched.length ? 1 : 0;

console.log(
  JSON.stringify({
    projectsScanned,
    scannedProjects,
    expiringKeys: findings.length,
    notificationDays: config.notificationDays,
    errors: errors.length,
    webhookStorageMode: config.webhookStorageMode,
    alwaysReportChannels: config.alwaysReportChannels,
    notifierResults,
  })
);

process.exit(exitCode);
