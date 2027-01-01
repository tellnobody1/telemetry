module Test.Aggregate (verify) where

import Prelude
import Aggregate (accept, bin, emptyInterval, percentile, record, seal, slot, startBuffer)
import Data.Array as Array
import Data.Foldable (foldl, for_)
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Number as Number
import Effect (Effect)
import Effect.Exception (throw)
import Metrics (renderInterval)
import Wire (ReportPayload(..))

check :: Boolean -> String -> Effect Unit
check ok message = unless ok (throw message)

checkP99 :: Map Int Number -> Number -> Number -> Effect Unit
checkP99 bins expectedCount exact = do
  let { count, p99Us } = percentile bins
  check (count == expectedCount) "Unexpected histogram count"
  check (95.0 * exact <= 100.0 * p99Us && 100.0 * p99Us <= 105.0 * exact)
    ("p99 outside tolerance for " <> show exact <> " µs")

verify :: Effect Unit
verify = do
  let
    sample exceptionMessage =
      { groupId: "read.timeout", exceptionType: "Timeout", exceptionMessage, frames: [ "pay", "调用", "attempt" ] }
    failure service message = Just { service, payload: ReportFailure (sample message) }
    timing operation = Just { service: "api", payload: ReportTiming { operation, durationUs: 0.0 } }
    gauge name value = Just { service: "api", payload: ReportGauge { name, value } }
    group = { service: "api", groupId: "read.timeout" }
    first = failure "api" "first"
    latest = failure "api" "latest"
    pending = record 70.0 latest (record 59.0 first (startBuffer 60.0))
    early = seal 60.0 pending
    later = seal 70.0 early.state
    idle = seal 80.0 later.state
  check (slot 599.0 == 590.0 && slot 600.0 == 600.0) "Incorrect interval boundary"
  check (Map.lookup group early.value.groups == Just { count: 1.0, first: 60.0, last: 60.0, sample: sample "first" })
    "Late report fell outside the assigned interval"
  check (Map.lookup group later.value.groups == Just { count: 1.0, first: 70.0, last: 70.0, sample: sample "latest" })
    "Sealing consumed the next interval"
  check (idle.value == emptyInterval && idle.state == startBuffer 90.0) "Idle interval failed to advance"

  let
    one = accept 60.0 first emptyInterval
    two = accept 65.0 latest one
    other = accept 65.0 (failure "other" "latest") two
    expected = Just { count: 2.0, first: 60.0, last: 65.0, sample: sample "latest" }
  check (Map.size other.groups == 2 && Map.lookup group other.groups == expected) "Error group or service isolation"
  check (renderInterval "run" 70.0 two == "") "Errors leaked into timing metrics"

  -- A group, a gauge and 8,190 timing bins share the same capacity.
  let
    full = foldl (\acc i -> accept 60.0 (timing (show i)) acc) (accept 60.0 (gauge "active" 9.0) one) (Array.range 1 8190)
    over = accept 64.0 (gauge "extra" 1.0) full
    dropped = accept 64.0 (failure "new" "ignored") (accept 64.0 (timing "extra") over)
    updated = accept 65.0 latest (accept 65.0 (timing "1") (accept 65.0 Nothing dropped))
    drained = accept 66.0 (gauge "active" 0.0) updated
  check (Map.size updated.bins == 8190 && Map.size updated.groups == 1) "Shared capacity exceeded"
  check (drained.lostGauges == 1.0 &&
    drained.gauges == Map.singleton { service: "api", name: "active" } { value: 0.0, lastUnix: 66.0 })
    "Existing gauge failed to replace its previous reading at capacity"
  check (updated.lost == 1.0 && updated.lostErrors == 1.0 && updated.malformed == 1.0) "Incorrect drop counters"
  check (Map.lookup group updated.groups == expected
    && Map.lookup { service: "api", operation: "1", bin: 0 } updated.bins == Just 2.0)
    "Existing entries failed to update at capacity"

  let
    five = Map.singleton (bin 1000000.0) 1.0
    hour = Map.insert (bin 100000.0) 99.0 five
    day = Map.insert (bin 10000.0) 9900.0 hour
    maximumUs = 4294967295.0
    single us = checkP99 (Map.singleton (bin us) 1.0) 1.0 us
  checkP99 five 1.0 1000000.0
  checkP99 hour 100.0 100000.0
  checkP99 day 10000.0 10000.0
  checkP99 (Map.insert (bin 1.0) 98.0 (Map.singleton (bin maximumUs) 2.0)) 100.0 maximumUs
  checkP99 Map.empty 0.0 0.0
  for_ (Array.range 0 2048) (single <<< Int.toNumber)
  for_ (Array.range 0 512) \i -> do
    let edge = Number.floor (Number.pow 2.0 (Int.toNumber i / 16.0))
    for_ [ edge - 1.0, edge, edge + 1.0 ] \us -> when (us <= maximumUs) (single us)
