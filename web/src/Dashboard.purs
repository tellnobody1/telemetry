module Dashboard (LatencyFilter(..), initial, received, view) where

import Prelude
import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (any)
import Data.JSDate as Date
import Data.Maybe (Maybe(..), isJust, maybe)
import Data.Number (floor)
import Data.Number.Format (toString)
import Data.String (joinWith)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Proto.Timestamp (isoFormat)
import React.Basic (JSX, ReactComponent, element, empty, fragment)
import React.Basic.DOM (text)
import React.Basic.DOM as D
import React.Basic.DOM.Events (target, targetValue)
import React.Basic.Events (handler)
import Web.DOM.Element as Element
import Wire (ErrorGroup, Latency, Snapshot, Window)

-- CSS Modules exports a static mapping at bundle time.
foreign import styles ::
  { dashboard :: String, notice :: String, meta :: String, table :: String
  , warning :: String, sample :: String, errors :: String, status :: String
  , fast :: String, moderate :: String, slow :: String
  , heading :: String, filterLabel :: String, filters :: String
  , greenDot :: String, yellowDot :: String, redDot :: String
  , updates :: String, dark :: String
  }

-- react-basic-dom does not yet provide this native element.
foreign import selectedContent :: ReactComponent {}

type State = { snapshot :: Maybe Snapshot, failed :: Boolean, updates :: Boolean }

initial :: State
initial = { snapshot: Nothing, failed: false, updates: false }

-- A different collector may still have an older cached snapshot. Keep the
-- newest complete set of windows together, including their coverage flags.
received :: Maybe Snapshot -> State -> State
received (Just snapshot) old
  | snapshot.cutoffUnix > 0.0
  , snapshot.cutoffUnix >= maybe 0.0 _.cutoffUnix old.snapshot
  , Array.sort (map _.seconds snapshot.windows) == [ 300.0, 3600.0, 86400.0 ] =
      { snapshot: Just snapshot, failed: false, updates: isJust old.snapshot }
received _ old = old { failed = true }

-- Parse the format once for all timestamps in the tables.
utc :: Date.JSDate -> String
utc = isoFormat "YYYY-MM-DD HH:mm:ss"

timestamp :: Number -> String
timestamp seconds
  | seconds == 0.0 = "unavailable"
  | otherwise = utc (Date.fromTime (seconds * 1000.0)) <> " UTC"

windowLabel :: Window -> String
windowLabel w
  | w.seconds == 300.0 = "5 min"
  | w.seconds == 3600.0 = "1 hour"
  | otherwise = "24 hours"

notice :: String -> JSX
notice message = D.p { className: styles.notice, role: "alert", children: [ text message ] }

meta :: String -> JSX
meta message = D.span { className: styles.meta, children: [ text message ] }

coverageWarning :: Boolean -> JSX
coverageWarning true = D.span { className: styles.warning, children: [ text "Incomplete" ] }
coverageWarning false = empty

data LatencyFilter = All | YellowOrRed | Red

type FilterControl = { selected :: LatencyFilter, select :: LatencyFilter -> Effect Unit }

thresholdUs :: LatencyFilter -> Number
thresholdUs All = 0.0
thresholdUs YellowOrRed = 300000.0
thresholdUs Red = 3000000.0

matchesLatency :: LatencyFilter -> Latency -> Boolean
matchesLatency All _ = true
matchesLatency selected t = t.count /= "0" && t.p99Us >= thresholdUs selected

latencyFilters :: FilterControl -> JSX
latencyFilters { selected, select } =
  let
    choices = [ All, YellowOrRed, Red ]
    value = toString <<< thresholdUs
    label All = "All"
    label choice = "≥ " <> durationLabel (thresholdUs choice)
    dot color = D.span { className: color }
    dots All = [ dot styles.greenDot, dot styles.yellowDot, dot styles.redDot ]
    dots YellowOrRed = [ dot styles.yellowDot, dot styles.redDot ]
    dots Red = [ dot styles.redDot ]
    option choice = D.option
      { key: value choice, value: value choice
      , children: [ D.span_ (dots choice), text (label choice) ]
      }
    description = "Filter p99 latency in any window"
  in fragment
    [ D.label { className: styles.filterLabel, htmlFor: "latency", children: [ text description ] }
    , D.select
        { className: styles.filters, id: "latency", title: description, value: value selected
        , onChange: handler targetValue \input ->
            case Array.find (\choice -> Just (value choice) == input) choices of
              Just choice -> select choice
              Nothing -> pure unit
        , children: Array.cons (D.button_ [ element selectedContent {} ]) (map option choices)
        }
    ]

view :: Boolean -> Effect Unit -> FilterControl -> State -> JSX
view dark toggleTheme filters { snapshot, failed, updates } = D.main
  { className: styles.dashboard
      <> (if dark then " " <> styles.dark else "")
      <> (if updates then " " <> styles.updates else "")
  , onDoubleClick: handler target \eventTarget ->
      case Element.fromEventTarget eventTarget of
        Just node | Array.elem (Element.localName node) [ "main", "header", "section" ] -> toggleTheme
        _ -> pure unit
  , children:
      [ D.header_
          [ D.h1_ [ text "Telemetry" ]
          , D.span { className: styles.status, children: [ text case snapshot of
              _ | failed -> "Updates interrupted"
              Nothing -> "Connecting…"
              Just current | current.stale -> "Metrics delayed"
              Just _ -> "Live updates every 10 seconds"
            ] }
          ]
      , case snapshot of
          Nothing | failed -> notice "Telemetry unavailable. Retrying automatically."
          Nothing -> D.p { role: "status", children: [ text "Loading telemetry…" ] }
          Just current -> snapshotView failed filters current
      ]
  }

snapshotView :: Boolean -> FilterControl -> Snapshot -> JSX
snapshotView failed filters snapshot =
  let
    windows = Array.sortWith _.seconds snapshot.windows
    missing = map windowLabel (Array.filter _.incomplete windows)
  in fragment
    [ D.p_ [ text ("Snapshot cutoff " <> timestamp snapshot.cutoffUnix) ]
    , if failed then notice "Showing stale data until updates resume."
      else if snapshot.stale then notice "Metrics unavailable. Showing stale data from the last successful snapshot."
      else empty
    , if Array.null missing then empty
      else notice ("Incomplete coverage for " <> joinWith ", " missing <> ". Some collector data is missing.")
    , if snapshot.samplesUnavailable && not snapshot.errorsIncomplete then notice "Some error examples are unavailable."
      else empty
    , D.section_
        [ D.div { className: styles.heading, children: [ D.h2_ [ text "p99 latency" ], latencyFilters filters ] }
        , latencyTable windows filters.selected
        ]
    , D.section_
        [ D.h2_ [ text "Errors" ]
        , errorTable snapshot.errors snapshot.errorsIncomplete
        ]
    ]

-- Include operations that occur only in an older window.
latencyTable :: Array Window -> LatencyFilter -> JSX
latencyTable windows selected =
  let
    cells = Array.concatMap (\w -> map (\x -> { id: Tuple x.service x.operation, seconds: w.seconds, value: x }) w.timings) windows
    groups = Array.groupBy (\a b -> a.id == b.id) (Array.sortWith _.id cells)
    visible = Array.filter (any (matchesLatency selected <<< _.value)) groups
    message = if Array.null groups then "No timings reported." else "No operations match this filter."
    heading w = D.th
      { scope: "col", key: windowLabel w
      , children: [ text (windowLabel w), coverageWarning w.incomplete ]
      }
    row group =
      let
        Tuple service name = (NEA.head group).id
        cell w = D.td
          { key: windowLabel w
          , children: [ maybe (text "—") (timing <<< _.value) (NEA.find (\v -> v.seconds == w.seconds) group) ]
          }
      in D.tr
        { key: show (Tuple service name)
        , children: Array.cons (D.th { scope: "row", children: [ text name, meta service ] }) (map cell windows)
        }
  in D.div
    { className: styles.table
    , children:
        [ D.table_
            [ D.thead_ [ D.tr_ (Array.cons (D.th { scope: "col", children: [ text "Operation", meta "Service" ] }) (map heading windows)) ]
            , D.tbody_ if Array.null visible then
                [ D.tr_ [ D.td { colSpan: 4, children: [ text message ] } ] ]
              else map row visible
            ]
        ]
    }

durationLabel :: Number -> String
durationLabel us
  | us < 1000.0 = toString us <> " µs"
  | us < 1000000.0 = toString (floor (us / 1000.0)) <> " ms"
  | otherwise = toString (floor (us / 1000000.0)) <> " s"

-- Restart the transition only when the displayed duration changes.
duration :: Number -> JSX
duration us =
  let
    label = durationLabel us
    color
      | us < thresholdUs YellowOrRed = styles.fast
      | us < thresholdUs Red = styles.moderate
      | otherwise = styles.slow
  in D.strong { key: label, className: color, children: [ text label ] }

timing :: Latency -> JSX
timing { count, p99Us } = fragment
  [ if count == "0" then D.strong_ [ text "—" ] else duration p99Us
  , meta (count <> if count == "1" then " timing" else " timings")
  ]

errorTable :: Array ErrorGroup -> Boolean -> JSX
errorTable errors incomplete =
  let
    newestFirst a b = compare b.lastUnix a.lastUnix
    row group = D.tr
      { key: show (Tuple group.service group.groupId)
      , children:
          [ D.th { scope: "row", children: [ errorDetails group ] }
          , D.td_ [ text (if group.count == "0" then "Count unavailable" else group.count) ]
          , D.td_ [ text (timestamp group.lastUnix) ]
          ]
      }
  in D.div
    { className: styles.table <> " " <> styles.errors
    , children:
        [ D.table_
            [ D.thead_ [ D.tr_
                [ D.th { scope: "col", children: [ text "Error group", meta "Service" ] }
                , D.th { scope: "col", children: [ text "Total count", coverageWarning incomplete ] }
                , D.th { scope: "col", children: [ text "Last seen ↓" ] }
                ] ]
            , D.tbody_ if Array.null errors then
                [ D.tr_ [ D.td { colSpan: 3, children: [ text (if incomplete then "Error data unavailable." else "No errors reported.") ] } ] ]
              else map row (Array.sortBy newestFirst errors)
            ]
        ]
    }

errorDetails :: ErrorGroup -> JSX
errorDetails group = D.details_
  [ D.summary_ [ text group.groupId, meta group.service ]
  , meta ("First seen " <> timestamp group.firstUnix)
  , if group.sampleUnix == 0.0 then meta "No example available."
    else D.div
      { className: styles.sample
      , children:
          [ meta ("Example " <> timestamp group.sampleUnix)
          , D.strong_ [ text group.exceptionType ]
          , D.p_ [ text group.exceptionMessage ]
          , D.pre_ [ text (joinWith "\n" group.frames) ]
          ]
      }
  ]
