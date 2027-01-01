module Test.Main (verify) where

import Prelude
import Connect (ServerStreamMethod(..))
import Dashboard (LatencyFilter(..), LatencySort(..), initial, received, view)
import Data.Array as Array
import Data.Foldable (for_)
import Data.Maybe (Maybe(..))
import Data.Nullable (toMaybe)
import Data.String (Pattern(..), contains, indexOf, split)
import Effect (Effect)
import Effect.Exception (throw)
import Proto.Uint8Array (Uint8Array, fromArray)
import React.Basic.DOM.Server (renderToStaticMarkup)
import Wire (getSnapshot, watchSnapshots)

check :: Boolean -> String -> Effect Unit
check ok problem = unless ok (throw problem)

-- Exercise both generated methods, stream interruptions and the rendered tables.
verify :: Uint8Array -> Effect Unit
verify fixture = do
  check (getSnapshot.path == "/telemetry.v1.Dashboard/GetSnapshot") "Incorrect Connect path"
  check (toMaybe (getSnapshot.input.encode {}) == Just (fromArray [])) "Expected empty request"
  let
    ServerStreamMethod watch = watchSnapshots
    decode = toMaybe <<< watch.output.decode
  check (watch.path == "/telemetry.v1.Dashboard/WatchSnapshots") "Incorrect streaming path"
  check (toMaybe (watch.input.encode {}) == Just (fromArray [])) "Expected empty stream request"
  check (decode (fromArray [ 8, 128 ]) == Nothing) "Truncated response accepted"
  case decode fixture of
    Nothing -> throw "Cannot decode the protoc snapshot"
    Just snapshot -> do
      let
        controls selected sort = { selected, select: const (pure unit), sort, setSort: const (pure unit) }
        renderWith dark selected sort positiveOnly = renderToStaticMarkup <<<
          view dark (pure unit) (controls selected sort) { positiveOnly, setPositiveOnly: const (pure unit) }
        sorted selected sort = renderWith false selected sort false
        filtered selected = sorted selected ByOperation
        render = filtered All
        current = received (Just snapshot) initial
        html = render current
        refreshed = received (Just (snapshot { cutoffUnix = snapshot.cutoffUnix + 10.0 })) current
        failed = received Nothing current
        degraded = received (Just (snapshot { stale = true, samplesUnavailable = true })) current
        idle = snapshot { errors = [], gauges = [], windows = map (_ { timings = [], incomplete = false }) snapshot.windows }
        recovered = render (received (Just idle) failed)
        redisDown = render (received (Just (snapshot { errors = [], errorsIncomplete = true, samplesUnavailable = true })) current)
        lagging = received (Just (idle { cutoffUnix = snapshot.cutoffUnix - 10.0 })) current
        missingWindows = received (Just (idle { windows = [] })) current
        incomplete = snapshot
          { errors = map (_ { count = "0", firstUnix = 0.0, lastUnix = 0.0 }) snapshot.errors
          , errorsIncomplete = true
          }
        partial = render (received (Just incomplete) current)
        checkDuration us color label = do
          let
            update w = w { timings = map (_ { p99Us = us }) w.timings }
            result = render (received (Just (snapshot { windows = map update snapshot.windows })) current)
          check (contains (Pattern ("<strong class=\"" <> color <> "_")) result
            && contains (Pattern (">" <> label <> "</strong>")) result)
            ("Expected " <> color <> " " <> label <> " for " <> show us <> " µs")
      check (toMaybe (getSnapshot.output.encode snapshot) == Just fixture) "Protobuf round trip changed bytes"
      check (not current.updates && not failed.updates && refreshed.updates) "Animate only after a second valid snapshot"
      check (not (contains (Pattern " dark_") html)
        && contains (Pattern " dark_") (renderWith true All ByOperation false refreshed)) "Expected optional dark theme"
      let
        addTimings w
          | w.seconds == 86400.0 = w { timings = w.timings <>
              [ { service: "billing", operation: "validate", count: "1", p99Us: 300000.0 }
              , { service: "orders", operation: "audit", count: "1", p99Us: 300000.0 }
              , { service: "billing", operation: "refund", count: "1", p99Us: 3000000.0 }
              , { service: "billing", operation: "empty", count: "0", p99Us: 3000000.0 }
              ] }
          | otherwise = w
        updated = received (Just (snapshot { windows = map addTimings snapshot.windows, errors = [], gauges = [] })) current
        yellowOrRed = filtered YellowOrRed updated
        red = filtered Red updated
        noMatch = filtered Red current
        checkOrder selected sort expected = do
          let
            result = sorted selected sort updated
            rows = Array.drop 1 (split (Pattern "<th scope=\"row\">") result)
            names = Array.mapMaybe (Array.head <<< split (Pattern "<")) rows
            direction = if sort == ByOperation then "ascending" else "descending"
          check (names == expected) ("Unexpected operation order " <> show names)
          check (Array.length (split (Pattern "aria-sort=") result) == 2
            && contains (Pattern ("aria-sort=\"" <> direction <> "\"")) result) "Expected one active sort header"
      checkOrder All ByOperation [ "audit", "empty", "pay", "pay", "refund", "validate" ]
      checkOrder All (ByP99 300.0) [ "pay", "audit", "empty", "pay", "refund", "validate" ]
      checkOrder All (ByP99 86400.0) [ "refund", "audit", "validate", "pay", "pay", "empty" ]
      checkOrder YellowOrRed (ByP99 3600.0) [ "pay", "audit", "refund", "validate" ]
      for_ [ "<select ", "<selectedcontent>", "Filter p99 latency in any window", "≥ 300 ms", "≥ 3 s"
           , "validate", "1 s", "100 ms", "10 ms" ] \part ->
        check (contains (Pattern part) yellowOrRed) ("Missing filtered content " <> part)
      for_ [ yellowOrRed, red ] \result -> do
        check (contains (Pattern "refund") result) "Missing red operation found only in the oldest window"
        check (not (contains (Pattern "9007199254740993 timings") result)) "Included green operation with same name"
        check (not (contains (Pattern ">empty<") result)) "Filtered by an unavailable p99"
      check (not (contains (Pattern "validate") red || contains (Pattern "100 ms") red))
        "Red filter included yellow operation"
      check (contains (Pattern "No operations match this filter.") noMatch
        && contains (Pattern ">17</td>") noMatch && contains (Pattern "Incomplete coverage") noMatch)
        "Expected filtered empty state with errors and coverage intact"
      check (contains (Pattern "No timings reported.") (filtered Red (received (Just idle) current)))
        "Filtered idle state should indicate no data"
      check (contains (Pattern ">1 timing</span></td>") html) "Expected plain timing count"
      case split (Pattern "<th scope=\"row\">workers.idle<span") noMatch of
        [ before, billing, checkout ] -> do
          for_ [ "<h2>Gauges</h2>", "Filter gauge values", "All", "&gt; 0", "Latest value" ] \part ->
            check (contains (Pattern part) before) ("Missing gauge control or heading " <> part)
          check (not (contains (Pattern "Last seen") before || contains (Pattern "11:58:45 UTC") billing
            || contains (Pattern "11:59:00 UTC") checkout)) "Unexpected gauge timestamp"
          check (contains (Pattern ">billing</span></th>") billing && contains (Pattern "<strong>12</strong>") billing
            && contains (Pattern ">Stale</span>") billing)
            "Older gauge missing value or stale warning"
          check (contains (Pattern ">checkout</span></th>") checkout && contains (Pattern "<strong>0</strong>") checkout
            && not (contains (Pattern ">Stale</span>") checkout))
            "A zero gauge at 60 seconds should still be current"
        _ -> throw "Expected a service below each gauge name after filtering latency"
      let
        positive = renderWith false All ByOperation true
        nonzero = positive current
        zeros = snapshot { gauges = map (_ { value = 0.0 }) snapshot.gauges }
        noGauges = positive (received (Just zeros) current)
        unavailable = positive (received (Just (idle { gaugesIncomplete = true })) current)
      check (Array.length (split (Pattern "workers.idle") nonzero) == 2
        && contains (Pattern "<strong>12</strong>") nonzero && not (contains (Pattern "<strong>0</strong>") nonzero)
        && contains (Pattern "0 µs") nonzero && contains (Pattern ">17</td>") nonzero)
        "Positive gauge filter should exclude only zero gauges and leave latency and errors intact"
      check (contains (Pattern "No gauges match this filter.") noGauges
        && contains (Pattern "Filter gauge values") noGauges && not (contains (Pattern "workers.idle") noGauges))
        "Missing empty state or controls after filtering out all gauges"
      check (contains (Pattern "Gauge data unavailable.") unavailable && contains (Pattern "Incomplete</span>") unavailable)
        "Gauge outage presented as idle"
      check (not (contains (Pattern "Gauges") recovered)) "Expired gauges still visible"
      case split (Pattern "<h2>Errors</h2>") html of
        [ _, errors ] -> do
          check (Array.length (split (Pattern "<summary>card") errors) == 3)
            "Expected one card error per service"
          check (not (contains (Pattern "5 min") errors || contains (Pattern "1 hour") errors || contains (Pattern "24 hours") errors))
            "Unexpected latency windows in errors"
          let position count = indexOf (Pattern (">" <> count <> "</td>")) errors
          check (position "17" /= Nothing && position "17" < position "9007199254740993")
            "Expected exact totals in descending last-seen order"
        _ -> throw "Missing errors section"
      checkDuration 999.0 "fast" "999 µs"
      checkDuration 1000.0 "fast" "1 ms"
      checkDuration 299999.0 "fast" "299 ms"
      checkDuration 300000.0 "moderate" "300 ms"
      checkDuration 999999.0 "moderate" "999 ms"
      checkDuration 1000000.0 "moderate" "1 s"
      checkDuration 2999999.0 "moderate" "2 s"
      checkDuration 3000000.0 "slow" "3 s"
      for_ [ "Live updates every 10 seconds", "2025-01-01 12:00:00 UTC", "Incomplete coverage for 1 hour."
           , "5 min", "1 hour", "24 hours", "checkout", "billing", "pay"
           , "1 s", "100 ms", "10 ms", "0 µs", "9007199254740993 timings"
           , "Total count", "Last seen", "Timeout"
           , "First seen 2025-01-01 10:00:00 UTC", ">2025-01-01 11:58:00 UTC</td>"
           , "Example 2025-01-01 11:40:00 UTC", "&lt;request&gt; expired"
           , "charge\npay\ncheckout", "No example available."
           ] \part -> check (contains (Pattern part) html) ("Missing content " <> part)
      check (contains (Pattern "unavailable") (render (received Nothing initial))) "Failure presented as idle"
      check (contains (Pattern "Updates interrupted") (render failed)) "Stream interruption missing"
      check (contains (Pattern "Metrics delayed") (render degraded)) "Stale snapshot presented as live"
      check (contains (Pattern "Live updates") recovered) "Stream recovery missing"
      for_ [ render failed, render degraded, render lagging, render missingWindows ] \stale -> do
        check (contains (Pattern "stale") stale) "Missing stale warning"
        check (contains (Pattern "100 ms") stale) "Dropped last available metrics"
      check (contains (Pattern "Incomplete</span></th><th scope=\"col\">Last seen") partial)
        "Missing independent error coverage warning"
      check (contains (Pattern "Count unavailable") partial) "Missing count displayed as zero"
      check (contains (Pattern "First seen unavailable") partial) "Missing timestamp displayed as Unix epoch"
      check (contains (Pattern ">unavailable</td>") partial) "Missing last seen displayed as Unix epoch"
      check (contains (Pattern "examples are unavailable") (render degraded)) "No example loss warning"
      check (contains (Pattern "Error data unavailable.") redisDown && contains (Pattern "100 ms") redisDown
        && not (contains (Pattern "No errors reported.") redisDown)) "Redis outage presented as idle or lost timings"
      check (contains (Pattern "No timings reported.") recovered) "Empty timings missing"
      check (contains (Pattern "No errors reported.") recovered) "Empty errors missing"
      check (not (contains (Pattern "stale") recovered || contains (Pattern "checkout") recovered)) "Snapshot failed to expire"
