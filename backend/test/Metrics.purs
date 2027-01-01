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
    window :: Boolean -> Array Json -> Maybe Window
    window isPartial result = Metrics.decodeWindow 600.0 300.0 (toJsonString { isPartial, "data": { result } })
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
    source = Metrics.identity "a" 590.0
    bins = Map.singleton { service: "api", operation: "read", bin: 0 } 99.0
    interval = emptyInterval { bins = bins, lost = 1.0, malformed = 2.0 }
  check (Metrics.renderInterval source 600.0 interval ==
    ("telemetry_bin{run=\"a\",born=\"590\",svc=\"api\",key=\"read\",bin=\"0\"} 99 600000\n"
      <> "telemetry_lost{run=\"a\",born=\"590\"} 1 600000\n"
      <> "telemetry_invalid{run=\"a\",born=\"590\"} 2 600000\n"))
    "Incorrect run, timestamp or metric labels"
