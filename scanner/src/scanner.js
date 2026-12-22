import { FoldersClient, ProjectsClient } from '@google-cloud/resource-manager';
import { google } from 'googleapis';

const MS_PER_DAY = 86_400_000;
const CLOUD_PLATFORM_SCOPE = 'https://www.googleapis.com/auth/cloud-platform';

function warn(scope, message) {
  console.warn(JSON.stringify({ level: 'warn', scope, message }));
}

function isAccessMissingError(error) {
  const code = error?.code ?? error?.status;
  return code === 403 || code === 404 || code === 'NOT_FOUND' || code === 'PERMISSION_DENIED';
}

async function listAll(listFn, request, extractItems) {
  const items = [];
  let pageToken;
  do {
    const response = await listFn({ ...request, pageToken });
    items.push(...(extractItems(response) ?? []));
    pageToken = response?.data?.nextPageToken;
  } while (pageToken);
  return items;
}

/** Recursively collects ACTIVE project IDs under a folder, tolerating 403/404. */
async function collectFolderProjects(folderId, errors) {
  const foldersClient = new FoldersClient();
  const projectsClient = new ProjectsClient();
  const projectIds = new Set();
  const visitedFolders = new Set([String(folderId)]);
  const stack = [String(folderId)];

  while (stack.length > 0) {
    const currentFolderId = stack.pop();
    const parent = `folders/${currentFolderId}`;
    try {
      // v3 resource-manager clients expose async iterables that handle paging.
      for await (const folder of foldersClient.listFoldersAsync({ parent })) {
        const childId = folder.name?.split('/').pop();
        if (childId && !visitedFolders.has(childId)) {
          visitedFolders.add(childId);
          stack.push(childId);
        }
      }
      for await (const project of projectsClient.listProjectsAsync({ parent })) {
        if (project.state === 'ACTIVE' && project.projectId) {
          projectIds.add(project.projectId);
        }
      }
    } catch (error) {
      if (isAccessMissingError(error)) {
        const message = `Skipping folder ${currentFolderId}: ${error.message}`;
        warn('folder-traversal', message);
        errors.push({ scope: `folder:${currentFolderId}`, message });
        continue;
      }
      throw error;
    }
  }
  return [...projectIds];
}

function evaluateKey(key, notificationDays, nowMs) {
  const validBeforeTime = key?.validBeforeTime;
  if (!validBeforeTime) return null;

  const year = Number(String(validBeforeTime).slice(0, 4));
  if (!Number.isFinite(year) || year >= 9999) return null;

  const expiresAtMs = Date.parse(validBeforeTime);
  if (!Number.isFinite(expiresAtMs)) return null;

  const daysRemaining = Math.floor((expiresAtMs - nowMs) / MS_PER_DAY);
  if (!notificationDays.includes(daysRemaining)) return null;

  return {
    projectId: key.projectId,
    serviceAccountEmail: key.serviceAccountEmail,
    keyId: String(key.name).split('/').pop(),
    expiresAt: new Date(expiresAtMs),
    daysRemaining,
  };
}

async function scanProject(projectId, iam, notificationDays, nowMs) {
  const findings = [];

  const accounts = await listAll(
    (req) => iam.projects.serviceAccounts.list(req),
    { name: `projects/${projectId}` },
    (response) => response?.data?.accounts
  );

  for (const account of accounts) {
    if (!account?.name) continue;

    const keys = await listAll(
      (req) => iam.projects.serviceAccounts.keys.list(req),
      { name: account.name, keyTypes: ['USER_MANAGED'] },
      (response) => response?.data?.keys
    );

    for (const key of keys) {
      const finding = evaluateKey(
        {
          ...key,
          projectId,
          serviceAccountEmail: account.email,
        },
        notificationDays,
        nowMs
      );
      if (finding) findings.push(finding);
    }
  }

  return findings;
}

/** Bounded worker pool: runs worker over items with at most `limit` in flight. */
async function runPool(items, limit, worker) {
  const queue = [...items];
  const results = [];
  const width = Math.max(1, Math.min(limit, items.length));
  const runners = Array.from({ length: width }, async () => {
    while (queue.length > 0) {
      const item = queue.shift();
      results.push(await worker(item));
    }
  });
  await Promise.all(runners);
  return results;
}

/**
 * Executes the full scan.
 *
 * @param {Object} config Parsed scanner configuration (env-derived).
 * @returns {Promise<{findings: import('./notifiers/base.js').ExpiringKey[],
 *                    projectsScanned: number, errors: Array<{scope: string, message: string}>}>}
 */
export async function scanProjects(config) {
  const errors = [];

  let folderDiscoveredProjects = [];
  for (const folderId of config.targetFolderIds) {
    const discovered = await collectFolderProjects(folderId, errors);
    folderDiscoveredProjects = folderDiscoveredProjects.concat(discovered);
  }

  const projectSet = new Set([...folderDiscoveredProjects, ...config.targetProjectIds]);
  for (const excluded of config.excludeProjectIds) {
    projectSet.delete(excluded);
  }
  const projectIds = [...projectSet];

  const auth = await google.auth.getClient({ scopes: [CLOUD_PLATFORM_SCOPE] });
  const iam = google.iam({ version: 'v1', auth });
  const nowMs = Date.now();

  const perProject = await runPool(projectIds, config.maxConcurrency, async (projectId) => {
    try {
      return await scanProject(projectId, iam, config.notificationDays, nowMs);
    } catch (error) {
      if (isAccessMissingError(error)) {
        const message = `Skipping project ${projectId}: ${error.message}`;
        warn('project-scan', message);
        errors.push({ scope: `project:${projectId}`, message });
        return [];
      }
      throw error;
    }
  });

  const findings = perProject.flat().sort((a, b) => a.daysRemaining - b.daysRemaining);

  return { findings, projectsScanned: projectIds.length, scannedProjects: projectIds, errors };
}
