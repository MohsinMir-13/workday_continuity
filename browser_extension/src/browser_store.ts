import type { KeyValueStore } from './queue.js';

/** chrome.storage.local as a KeyValueStore. Contents stay on this browser profile. */
export function chromeStore(): KeyValueStore {
  const area = chrome.storage.local;
  return {
    async get(key) {
      const result = await area.get(key);
      return result[key];
    },
    async set(key, value) {
      await area.set({ [key]: value });
    },
    async remove(key) {
      await area.remove(key);
    },
  };
}
