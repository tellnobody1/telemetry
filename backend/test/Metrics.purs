module Test.Metrics (verify) where

import Prelude
import Aggregate (emptyInterval)
import Data.Argonaut.Core (Json)
import Data.Argonaut.Encode (class EncodeJson, encodeJson, toJsonString)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Exception (throw)
import Metrics as Metrics
import Wire (Window)

row :: forall a. EncodeJson a => a -> String -> Json
row metric count = encodeJson { metric, value: Tuple 600 count }

run :: String -> String -> String -> String -> String -> Array Json
run name born closed edge status =
  let marker part = row { run: name, born, part }
  in [ marker "closed" closed, marker "edge" edge, marker "status" status ]

verify :: Effect Unit
verify = do
  let
    check ok message = unless ok (throw message)
    live = run "a" "0" "30" "600" "1"
    summary isPartial result = Metrics.decodeWindow 600.0 300.0 (toJsonString { isPartial, "data": { result } })
    window :: Boolean -> Array Json -> Maybe Window
    window isPartial result = _.window <$> summary isPartial result
    gap rows = _.incomplete <$> window false rows
    bin index = row { part: "bin", svc: "api", key: "read", bin: index }
  check (gap (live <> run "b" "550" "5" "600" "1") == Just false) "Late join"
  check (gap (live <> run "b" "550" "3" "580" "2") == Just false) "Graceful departure"
  check (gap (live <> run "b" "550" "3" "580" "1") == Just true) "Missed departure"
  check (gap (run "a" "0" "29" "600" "1") == Just true) "Gap hidden by later heartbeat"
  check (gap [] == Just true) "Missing collectors"
  check (gap (live <> [ row { part: "lost" } "1" ]) == Just true) "Dropped timings"
  check ((_.incomplete <$> window true live) == Just true) "Partial query"
  check (window false [ bin "1" "7x" ] == Nothing) "Malformed count"
  let merged = window false (live <> [ bin "0" "98", bin "1" "1", bin "0" "1" ])
  check ((_.timings <$> merged) == Just [ { service: "api", operation: "read", count: "100", p99Us: 0.0 } ])
    "Merge equal bins before selecting the rank"
  let
    gauge name svc part = row { run: name, svc, part, key: "active" }
    samples =
      [ gauge "a" "api" "seen" "600", gauge "b" "api" "gauge" "99"
      , gauge "a" "worker" "gauge" "3", gauge "a" "api" "gauge" "0"
      , gauge "b" "api" "seen" "599", gauge "a" "worker" "seen" "301"
      ]
    readings = summary false (live <> samples)
    gaugeGap rows = _.gaugesIncomplete <$> summary false (live <> rows)
    loss = [ row { part: "gauge_lost" } "1" ]
  check ((_.gauges <$> readings) == Just
    [ { service: "api", name: "active", value: 0.0, lastUnix: 599.0 }
    , { service: "worker", name: "active", value: 3.0, lastUnix: 300.0 }
    ]) "Newest gauge per service, including zero and the lower cutoff"
  check (gaugeGap samples == Just false && gaugeGap [ gauge "a" "api" "seen" "600" ] == Just true)
    "Incomplete gauge pair"
  check (gaugeGap loss == Just true && gap (live <> loss) == Just false
    && gaugeGap [ row { part: "lost" } "1" ] == Just false) "Gauge and latency drops are independent"
  check ((_.gaugesIncomplete <$> summary true live) == Just true) "Partial gauge query"
  let
    source = Metrics.identity "a" 590.0
    bins = Map.singleton { service: "api", operation: "read", bin: 0 } 99.0
    gauges = Map.singleton { service: "api", name: "active" } { value: 0.0, lastUnix: 594.0 }
    interval = emptyInterval { bins = bins, gauges = gauges, lost = 1.0, lostGauges = 3.0, malformed = 2.0 }
  check (Metrics.renderInterval source 600.0 interval ==
    ("telemetry_bin{run=\"a\",born=\"590\",svc=\"api\",key=\"read\",bin=\"0\"} 99 600000\n"
      <> "telemetry_gauge{run=\"a\",born=\"590\",svc=\"api\",key=\"active\"} 0 595000\n"
      <> "telemetry_lost{run=\"a\",born=\"590\"} 1 600000\n"
      <> "telemetry_gauge_lost{run=\"a\",born=\"590\"} 3 600000\n"
      <> "telemetry_invalid{run=\"a\",born=\"590\"} 2 600000\n"))
    "Incorrect run, timestamp or metric labels"
