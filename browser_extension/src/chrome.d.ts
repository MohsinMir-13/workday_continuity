// Minimal typings for the WebExtension APIs this project uses, so it builds
// without @types/chrome. Chrome, Edge, Firefox (MV3) and Safari expose these
// on the `chrome` namespace with promise support.
declare namespace chrome {
  namespace runtime {
    interface MessageSender { tab?: { id?: number } }
    const onMessage: {
      addListener(
        cb: (message: unknown, sender: MessageSender, sendResponse: (response: unknown) => void) => boolean | void,
      ): void;
    };
    const onInstalled: { addListener(cb: () => void): void };
    const onStartup: { addListener(cb: () => void): void };
    function sendMessage(message: unknown): Promise<unknown>;
    function openOptionsPage(): Promise<void>;
    function getURL(path: string): string;
    const lastError: { message?: string } | undefined;
  }
  namespace storage {
    interface Area {
      get(keys: string | string[]): Promise<Record<string, unknown>>;
      set(items: Record<string, unknown>): Promise<void>;
      remove(keys: string | string[]): Promise<void>;
    }
    const local: Area;
  }
  namespace contextMenus {
    interface OnClickData {
      menuItemId: string | number;
      selectionText?: string;
      pageUrl?: string;
      linkUrl?: string;
    }
    function create(props: { id: string; title: string; contexts: string[] }): void;
    function removeAll(): Promise<void>;
    const onClicked: { addListener(cb: (info: OnClickData, tab?: tabs.Tab) => void): void };
  }
  namespace alarms {
    function create(name: string, info: { periodInMinutes: number; delayInMinutes?: number }): void;
    const onAlarm: { addListener(cb: (alarm: { name: string }) => void): void };
  }
  namespace action {
    function setBadgeText(details: { text: string }): Promise<void>;
    function setBadgeBackgroundColor(details: { color: string }): Promise<void>;
  }
  namespace tabs {
    interface Tab { id?: number; url?: string; title?: string }
    function query(info: { active: boolean; currentWindow: boolean }): Promise<Tab[]>;
    function create(props: { url: string }): Promise<Tab>;
  }
  namespace scripting {
    function executeScript(injection: {
      target: { tabId: number };
      func: () => unknown;
    }): Promise<Array<{ result?: unknown }>>;
  }
}
