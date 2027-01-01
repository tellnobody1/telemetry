-- One batch from the collector's ordered writer. Each key has a count,
-- first and last occurrence (Unix seconds), and a redacted example.
local run = 'run:' .. ARGV[1]
local start = tonumber(ARGV[2])
local now = tonumber(redis.call('TIME')[1])
local month = 31 * 86400

for i, key in ipairs(KEYS) do
    local offset = 4 * (i - 1) + 3
    local n, first, last, sample = unpack(ARGV, offset, offset + 3)
    local expires = tonumber(last) + month
    local previous = redis.call('HMGET', key, run, 'first', 'last')
    -- Each collector closes slots in order. Keep only its newest slot,
    -- and let the field expire even if other collectors keep the key alive.
    if expires > now and (not previous[1] or start > tonumber(previous[1])) then
        redis.call('HINCRBY', key, 'count', n)
        redis.call('HSET', key, run, start)
        redis.call('HEXPIREAT', key, expires, 'FIELDS', 1, run)
        if not previous[2] or tonumber(first) < tonumber(previous[2]) then
            redis.call('HSET', key, 'first', first)
        end
        if not previous[3] or tonumber(last) > tonumber(previous[3]) then
            redis.call('HSET', key, 'last', last, 'sample', sample)
            redis.call('EXPIREAT', key, expires)
        end
    end
end
return redis.status_reply('OK')
