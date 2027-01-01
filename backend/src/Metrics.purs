module Metrics (identity, point, renderInterval, writeMetrics, loadWindow, decodeWindow) where

import Prelude hiding (identity)

import Aggregate (Interval, percentile)
import Connect.Http (readText, status, withRequest)
import Control.Alternative (guard)
import Data.Argonaut.Decode (JsonDecodeError, fromJsonString)
import Data.Either (Either, hush)
import Data.Foldable (foldM)
import Data.FoldableWithIndex (foldMapWithIndex, foldlWithIndex)
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Number as Number
import Data.Number.Format (toString)
import Data.String (joinWith)
import Data.Tuple (Tuple(..))
import Effect.Aff (Aff, error, throwError)
import Effect.Class (liftEffect)
import Foreign.Object (Object)
import Foreign.Object as Object
import Wire (GaugeReading, Window)

foreign import form :: { query :: String, time :: String } -> String

-- The full import and query URLs can point at different cluster gateways.
post :: String -> String -> String -> Aff String
post url mime body = withRequest url options 3000 \response -> do
  code <- liftEffect (status response)
  unless (code >= 200 && code < 300) $ throwError (error "VictoriaMetrics request failed")
  readText response
  where
  options = { method: "POST", headers: { "Content-Type": mime }, body, redirect: "error" }

-- Replays use the same run, interval end and count for 1 ms deduplication.
identity :: String -> Number -> String
identity run born = "run=\"" <> run <> "\",born=\"" <> toString born <> "\""

point :: String -> Number -> String -> String -> Number -> String
point source timestamp metric labels count =
  "telemetry_" <> metric <> "{" <> source <> labels <> "} " <> toString count <> " " <> toString timestamp <> "000\n"

renderInterval :: String -> Number -> Interval -> String
renderInterval source end interval =
  foldMapWithIndex timing interval.bins <> foldMapWithIndex gauge interval.gauges
    <> counter "lost" interval.lost <> counter "gauge_lost" interval.lostGauges <> counter "invalid" interval.malformed
  where
  emit = point source end
  labels service key = ",svc=\"" <> service <> "\",key=\"" <> key <> "\""
  timing { service, operation, bin } = emit "bin" (labels service operation <> ",bin=\"" <> show bin <> "\"")
  -- One point per interval. Use the right edge of its receive second to
  -- preserve ordering across runs and the same half-open cutoff as timings.
  gauge { service, name } { value, lastUnix } = point source (lastUnix + 1.0) "gauge" (labels service name) value
  counter name count = if count > 0.0 then emit name "" count else ""

writeMetrics :: String -> String -> Aff Unit
writeMetrics url body = unless (body == "") $ void (post url "text/plain; charset=utf-8" body)

-- The presence range includes the preceding edge to detect a missing first interval.
metricsQuery :: Number -> String
metricsQuery seconds = joinWith " or " $
  [ tag "bin" ("sum by(svc,key,bin)(sum_over_time(telemetry_bin" <> window <> "))")
  , tag "lost" ("sum(sum_over_time(telemetry_lost" <> window <> "))")
  , tag "closed" ("count_over_time(telemetry_closed" <> window <> ")")
  , tag "status" ("max_over_time(" <> presence <> ")")
  , tag "edge" ("tlast_over_time(" <> presence <> ")")
  ] <> if seconds == 300.0 then
    [ tag "gauge" "last_over_time(telemetry_gauge[300s])"
    , tag "seen" "tlast_over_time(telemetry_gauge[300s])"
    , tag "gauge_lost" "sum(sum_over_time(telemetry_gauge_lost[300s]))"
    ]
  else []
  where
  window = "[" <> toString seconds <> "s]"
  presence = "telemetry_presence[" <> toString (seconds + 10.0) <> "s]"
  tag name expression = "label_set(" <> expression <> ",\"part\",\"" <> name <> "\")"

type MetricRow = { metric :: Object String, value :: Tuple Number String }
type Result = { isPartial :: Maybe Boolean, "data" :: { result :: Array MetricRow } }
type Markers = { closed :: Number, edge :: Number, status :: Number }
type Runs = Map (Tuple String Number) Markers
type GaugeSeries = Map { service :: String, name :: String, run :: String }
  { value :: Maybe Number, lastUnix :: Maybe Number }
type Rollup =
  { timings :: Map (Tuple String String) (Map Int Number)
  , runs :: Runs
  , lost :: Boolean
  , gauges :: GaugeSeries
  , lostGauges :: Boolean
  }

-- Reject malformed values instead of including a numeric prefix in the rollup.
natural :: String -> Maybe Number
natural value = do
  n <- Number.fromString value
  guard (n >= 0.0 && n <= 9007199254740991.0 && Number.floor n == n && toString n == value)
  pure n

mergeRow :: Rollup -> MetricRow -> Maybe Rollup
mergeRow rollup { metric, value: Tuple _ value } = do
  count <- natural value
  part <- label "part"
  case part of
    "lost" -> pure rollup { lost = rollup.lost || count > 0.0 }
    "gauge_lost" -> pure rollup { lostGauges = rollup.lostGauges || count > 0.0 }
    "gauge" -> do
      guard (count <= 4294967295.0)
      gauge (_ { value = Just count })
    "seen" -> gauge (_ { lastUnix = Just (count - 1.0) })
    "closed" -> mark (_ { closed = count })
    "edge" -> mark (_ { edge = count })
    "status" -> mark (_ { status = count })
    "bin" -> do
      key <- Tuple <$> label "svc" <*> label "key"
      index <- label "bin" >>= Int.fromString
      guard (index >= 0 && index <= 512)
      let merge = Just <<< Map.insertWith (+) index count <<< fromMaybe Map.empty
      pure rollup { timings = Map.alter merge key rollup.timings }
    _ -> Nothing
  where
  label key = Object.lookup key metric
  gauge update = do
    service <- label "svc"
    name <- label "key"
    run <- label "run"
    let merge = Just <<< update <<< fromMaybe { value: Nothing, lastUnix: Nothing }
    pure rollup { gauges = Map.alter merge { service, name, run } rollup.gauges }
  mark update = do
    run <- label "run"
    born <- label "born" >>= natural
    let merge = Just <<< update <<< fromMaybe { closed: 0.0, edge: 0.0, status: 0.0 }
    pure rollup { runs = Map.alter merge (Tuple run born) rollup.runs }

-- A run that disappears without a stop marker still owes every interval up to
-- the cutoff. Its last presence edge eventually ages out of this window.
coverageGap :: Number -> Number -> Runs -> Boolean
coverageGap cutoff seconds runs = not (Map.any active runs) || Map.anyWithKey missing runs
  where
  active markers = markers.status == 1.0 && markers.edge == cutoff
  missing (Tuple _ born) markers =
    let
      end = if markers.status == 2.0 then markers.edge else cutoff
      start = max (cutoff - seconds) born
    in markers.edge == 0.0 || markers.closed /= (end - start) / 10.0

-- Join each run's reading to its own timestamp before selecting the newest.
-- Map traversal gives equal-second ties a stable run order.
latestGauges :: Number -> GaugeSeries -> { readings :: Map (Tuple String String) GaugeReading, gap :: Boolean }
latestGauges cutoff = foldlWithIndex collect { readings: Map.empty, gap: false }
  where
  collect { service, name } acc { value: Just value, lastUnix: Just lastUnix }
    | lastUnix >= cutoff - 300.0 && lastUnix < cutoff =
        let
          newest a b = if a.lastUnix > b.lastUnix then a else b
          reading = { service, name, value, lastUnix }
        in acc { readings = Map.insertWith newest (Tuple service name) reading acc.readings }
  collect _ acc _ = acc { gap = true }

type Summary = { window :: Window, gauges :: Array GaugeReading, gaugesIncomplete :: Boolean }

decodeWindow :: Number -> Number -> String -> Maybe Summary
decodeWindow cutoff seconds body = do
  result <- hush (fromJsonString body :: Either JsonDecodeError Result)
  rollup <- foldM mergeRow
    { timings: Map.empty, runs: Map.empty, lost: false, gauges: Map.empty, lostGauges: false } result."data".result
  let
    partial = fromMaybe false result.isPartial || coverageGap cutoff seconds rollup.runs
    { readings, gap } = latestGauges cutoff rollup.gauges
    timing (Tuple (Tuple service operation) bins) =
      let { count, p99Us } = percentile bins
      in { service, operation, count: toString count, p99Us }
    window = { seconds, timings: map timing (Map.toUnfoldable rollup.timings), incomplete: partial || rollup.lost }
  pure
    { window, gauges: map (\(Tuple _ reading) -> reading) (Map.toUnfoldable readings)
    , gaugesIncomplete: seconds == 300.0 && (partial || rollup.lostGauges || gap)
    }

loadWindow :: String -> Number -> Number -> Aff Summary
loadWindow url cutoff seconds = do
  let body = form { query: metricsQuery seconds, time: toString cutoff }
  result <- post url "application/x-www-form-urlencoded" body
  case decodeWindow cutoff seconds result of
    Nothing -> throwError (error "Invalid VictoriaMetrics response")
    Just window -> pure window
