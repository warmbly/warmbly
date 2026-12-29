package climit

import (
	"context"
	"time"

	"github.com/redis/go-redis/v9"
)

// limitScript counts and opens the window in one step, so no counter is left without an expiry.
var limitScript = redis.NewScript(`
local n = redis.call("INCR", KEYS[1])
if redis.call("PTTL", KEYS[1]) < 0 then redis.call("PEXPIRE", KEYS[1], ARGV[1]) end
return n`)

func Limit(ctx context.Context, r redis.Scripter, key string, ttl time.Duration) (int64, error) {
	return limitScript.Run(ctx, r, []string{key}, max(ttl.Milliseconds(), 1)).Int64()
}
