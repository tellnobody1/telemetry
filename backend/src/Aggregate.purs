module Aggregate
  ( Occurrences, Interval, Buffer, slot, bin, percentile
  , emptyInterval, accept, startBuffer, record, seal
  ) where

import Prelude

import Data.Foldable (sum)
import Data.FoldableWithIndex (foldlWithIndex)
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Number as Number
import Wire (Failure, Report, ReportPayload(..))

-- Seconds and durations are unsigned on the wire, beyond signed Int range.
slot :: Number -> Number
slot now = Number.floor (now / 10.0) * 10.0

-- Keep zero separate. Positive bins have a ratio of 2^(1/16).
bin :: Number -> Int
bin 0.0 = 0
bin us = 1 + Int.floor (16.0 * Number.log us / Number.ln2)

estimate :: Int -> Number
estimate 0 = 0.0
estimate index = min 4294967295.0 $ Number.round $ Number.pow 2.0 ((Int.toNumber index - 0.5) / 16.0)

percentile :: Map Int Number -> { count :: Number, p99Us :: Number }
percentile bins =
  let
    count = sum bins
    rank = count - Number.floor (count / 100.0)
    select index state n
      | state.remaining <= 0.0 = state
      | otherwise = { remaining: state.remaining - n, index }
    result = foldlWithIndex select { remaining: rank, index: 0 } bins
  in { count, p99Us: estimate result.index }

type Occurrences = { count :: Number, first :: Number, last :: Number, sample :: Failure }

type Interval =
  { bins :: Map { service :: String, operation :: String, bin :: Int } Number
  , groups :: Map { service :: String, groupId :: String } Occurrences
  , gauges :: Map { service :: String, name :: String } { value :: Number, lastUnix :: Number }
  , lost :: Number
  , lostErrors :: Number
  , lostGauges :: Number
  , malformed :: Number
  }

emptyInterval :: Interval
emptyInterval =
  { bins: Map.empty, groups: Map.empty, gauges: Map.empty
  , lost: 0.0, lostErrors: 0.0, lostGauges: 0.0, malformed: 0.0
  }

-- Saturation only drops new keys. Each store has its own coverage warning.
accept :: Number -> Maybe Report -> Interval -> Interval
accept _ Nothing batch = batch { malformed = batch.malformed + 1.0 }
accept now (Just { service, payload }) batch = case payload of
  ReportTiming { operation, durationUs } ->
    let key = { service, operation, bin: bin durationUs }
    in if full && not (Map.member key batch.bins)
      then batch { lost = batch.lost + 1.0 }
      else batch { bins = Map.insertWith (+) key 1.0 batch.bins }
  ReportFailure sample ->
    let
      key = { service, groupId: sample.groupId }
      add Nothing = Just { count: 1.0, first: now, last: now, sample }
      add (Just old) = Just (old { count = old.count + 1.0, last = now, sample = sample })
    in if full && not (Map.member key batch.groups)
      then batch { lostErrors = batch.lostErrors + 1.0 }
      else batch { groups = Map.alter add key batch.groups }
  ReportGauge { name, value } ->
    let key = { service, name }
    in if full && not (Map.member key batch.gauges)
      then batch { lostGauges = batch.lostGauges + 1.0 }
      else batch { gauges = Map.insert key { value, lastUnix: now } batch.gauges }
  where
  full = Map.size batch.bins + Map.size batch.groups + Map.size batch.gauges >= 8192

-- Receive synchronously while the single ordered writer awaits the stores.
type Buffer = { edge :: Number, pending :: Map Number Interval }

startBuffer :: Number -> Buffer
startBuffer edge = { edge, pending: Map.empty }

record :: Number -> Maybe Report -> Buffer -> Buffer
record now report buffer =
  let
    received = max buffer.edge now
    add = Just <<< accept received report <<< fromMaybe emptyInterval
  in buffer { pending = Map.alter add (slot received) buffer.pending }

seal :: Number -> Buffer -> { state :: Buffer, value :: Interval }
seal start { pending } =
  { state: { edge: start + 10.0, pending: Map.delete start pending }
  , value: fromMaybe emptyInterval (Map.lookup start pending)
  }
