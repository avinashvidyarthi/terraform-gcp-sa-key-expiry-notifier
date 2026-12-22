/**
 * Shared contracts for notification channels.
 *
 * @typedef {Object} ExpiringKey
 * @property {string}  projectId            GCP project containing the key.
 * @property {string}  serviceAccountEmail Owner service account email.
 * @property {string}  keyId                Unique key ID (last segment of the key resource name).
 * @property {Date}    expiresAt            Key expiry timestamp (UTC).
 * @property {number}  daysRemaining        Whole days until expiry; negative when already expired.
 */

/**
 * @typedef {Object} ScanMetadata
 * @property {number[]} notificationDays   Configured day-remaining checkpoints.
 * @property {string}  webhookStorageMode  Secret Manager or plain env injection mode.
 */

/** Base class for notification channel implementations. */
export class BaseNotifier {
  /**
   * @param {string} name Channel key reported in dispatch results (e.g. "discord").
   */
  constructor(name) {
    this.name = name;
  }

  /**
   * Deliver findings for this channel.
   *
   * @param {ExpiringKey[]} findings Sorted ascending by daysRemaining.
   * @param {ScanMetadata} metadata
   * @returns {Promise<void>}
   * @throws {Error} Always; concrete channels must override.
   */
  async send(_findings, _metadata) {
    throw new Error(`${this.constructor.name} must implement send(findings, metadata)`);
  }
}
