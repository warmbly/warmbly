// Node 25 and later define a global localStorage that does not work without --localstorage-file, and vitest's jsdom environment keeps an existing global, so tests get an in-memory one.
class MemoryStorage implements Storage {
    private items = new Map<string, string>();
    get length() {
        return this.items.size;
    }
    clear() {
        this.items.clear();
    }
    getItem(key: string) {
        return this.items.get(String(key)) ?? null;
    }
    key(index: number) {
        return [...this.items.keys()][index] ?? null;
    }
    removeItem(key: string) {
        this.items.delete(String(key));
    }
    setItem(key: string, value: string) {
        this.items.set(String(key), String(value));
    }
    [name: string]: unknown;
}

for (const name of ["localStorage", "sessionStorage"] as const) {
    let usable = false;
    try {
        usable = typeof globalThis[name]?.clear === "function";
    } catch {
        usable = false;
    }
    if (!usable) {
        Object.defineProperty(globalThis, name, { value: new MemoryStorage(), configurable: true, writable: true });
    }
}
