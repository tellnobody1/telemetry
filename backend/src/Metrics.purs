module Metrics (identity, point, renderInterval, writeMetrics, loadWindow, decodeWindow) where

import Prelude hiding (identity)

import Aggregate (Interval, percentile)
import Connect.Http (readText, status, withRequest)
import Control.Alternative (guard)
import Data.Argonaut.Decode (JsonDecodeError, fromJsonString)
import Data.Either (Either, hush)
import Data.Foldable (foldM)
import Data.FoldableWithIndex (foldMapWithIndex)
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
import Wire (Window)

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
  foldMapWithIndex timing interval.bins <> counter "lost" interval.lost <> counter "invalid" interval.malformed
  where
  emit = point source end
  timing { service, operation, bin } = emit "bin"
    (",svc=\"" <> service <> "\",key=\"" <> operation <> "\",bin=\"" <> show bin <> "\"")
  counter name count = if count > 0.0 then emit name "" count else ""

writeMetrics :: String -> String -> Aff Unit
writeMetrics url body = unless (body == "") $ void (post url "text/plain; charset=utf-8" body)

-- The presence range includes the preceding edge to detect a missing first interval.
metricsQuery :: Number -> String
metricsQuery seconds = joinWith " or "
  [ tag "bin" ("sum by(svc,key,bin)(sum_over_time(telemetry_bin" <> window <> "))")
  , tag "lost" ("sum(sum_over_time(telemetry_lost" <> window <> "))")
  , tag "closed" ("count_over_time(telemetry_closed" <> window <> ")")
  , tag "status" ("max_over_time(" <> presence <> ")")
  , tag "edge" ("tlast_over_time(" <> presence <> ")")
  ]
  where
  window = "[" <> toString seconds <> "s]"
  presence = "telemetry_presence[" <> toString (seconds + 10.0) <> "s]"
  tag name expression = "label_set(" <> expression <> ",\"part\",\"" <> name <> "\")"

type MetricRow = { metric :: Object String, value :: Tuple Number String }
type Result = { isPartial :: Maybe Boolean, "data" :: { result :: Array MetricRow } }
type Markers = { closed :: Number, edge :: Number, status :: Number }
type Runs = Map (Tuple String Number) Markers
type Rollup =
  { timings :: Map (Tuple String String) (Map Int Number)
  , runs :: Runs
  , lost :: Boolean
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

decodeWindow :: Number -> Number -> String -> Maybe Window
decodeWindow cutoff seconds body = do
  result <- hush (fromJsonString body :: Either JsonDecodeError Result)
  rollup <- foldM mergeRow { timings: Map.empty, runs: Map.empty, lost: false } result."data".result
  let
    incomplete = fromMaybe false result.isPartial || rollup.lost || coverageGap cutoff seconds rollup.runs
    timing (Tuple (Tuple service operation) bins) =
      let { count, p99Us } = percentile bins
      in { service, operation, count: toString count, p99Us }
  pure { seconds, timings: map timing (Map.toUnfoldable rollup.timings), incomplete }

loadWindow :: String -> Number -> Number -> Aff Window
loadWindow url cutoff seconds = do
  let body = form { query: metricsQuery seconds, time: toString cutoff }
  result <- post url "application/x-www-form-urlencoded" body
  case decodeWindow cutoff seconds result of
    Nothing -> throwError (error "Invalid VictoriaMetrics response")
    Just window -> pure window
