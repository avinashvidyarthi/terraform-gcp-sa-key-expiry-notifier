import { DiscordNotifier } from './discord.js';

/** Channel key -> notifier class. New channels register here and add a YAML channel block. */
const implementations = {
  discord: DiscordNotifier,
};

export function supportedChannels() {
  return Object.keys(implementations);
}

/**
 * Instantiate one notifier per enabled channel.
 *
 * @param {string[]} enabledChannels
 * @returns {import('./base.js').BaseNotifier[]}
 * @throws {Error} When any enabled channel has no implementation or lacks its
 *                 webhook configuration (constructors validate env vars).
 */
export function createNotifiers(enabledChannels) {
  const unknown = enabledChannels.filter((channel) => !implementations[channel]);
  if (unknown.length > 0) {
    throw new Error(
      `No notifier implementation for enabled channel(s): ${unknown.join(', ')}. ` +
        `Supported channels: ${supportedChannels().join(', ')}.`
    );
  }
  return enabledChannels.map((channel) => new implementations[channel]());
}
