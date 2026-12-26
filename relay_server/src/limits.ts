/** Token bucket per key with a hard cap on tracked keys, so memory cannot be exhausted by new keys. */
export class RateLimiter {
  private readonly buckets = new Map<string, { tokens: number; last: number }>();

  constructor(
    private readonly capacity: number,
    private readonly refillPerMs: number,
    private readonly maxKeys = 10_000,
  ) {}

  /** Returns 0 if allowed, otherwise the number of milliseconds to wait. */
  take(key: string, now: number, cost = 1): number {
    let bucket = this.buckets.get(key);
    if (bucket) {
      this.buckets.delete(key); // re-insert below to keep recency order
      bucket.tokens = Math.min(this.capacity, bucket.tokens + (now - bucket.last) * this.refillPerMs);
      bucket.last = now;
    } else {
      bucket = { tokens: this.capacity, last: now };
      if (this.buckets.size >= this.maxKeys) {
        const oldest = this.buckets.keys().next().value;
        if (oldest !== undefined) this.buckets.delete(oldest);
      }
    }
    let wait = 0;
    if (bucket.tokens >= cost) bucket.tokens -= cost;
    else wait = Math.ceil((cost - bucket.tokens) / this.refillPerMs);
    this.buckets.set(key, bucket);
    return wait;
  }

  get size(): number {
    return this.buckets.size;
  }
}
