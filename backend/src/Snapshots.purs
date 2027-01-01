module Snapshots (Cache, create, epoch, refreshLoop, current, subscribe) where

import Prelude

import Aggregate (slot)
import Control.Parallel (parTraverse)
import Data.DateTime.Instant (unInstant)
import Data.Either (Either(..))
import Data.Foldable (any, foldMap)
import Data.Maybe (Maybe(..))
import Data.Number as Number
import Effect (Effect)
import Effect.AVar (AVar)
import Effect.Aff (Aff, Milliseconds(..), attempt, delay, parallel, sequential)
import Effect.Aff.AVar as AVar
import Effect.Class (liftEffect)
import Effect.Console (log)
import Effect.Now (now)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Metrics (loadWindow)
import Proto.Message (encode)
import Proto.Uint8Array (Uint8Array)
import Redis as Redis
import Wire (Snapshot, msgSnapshot)

epoch :: Effect Number
epoch = do
  Milliseconds ms <- unInstant <$> now
  pure (Number.floor (ms / 1000.0))

-- Encode each refresh once for all readers. Startup waits for an initial
-- refresh, while a failed first refresh is an explicit service outage.
data State = Starting | Unavailable | Current Snapshot Uint8Array

newtype Cache = Cache (Ref { state :: State, changed :: AVar Unit })

create :: Aff Cache
create = do
  changed <- AVar.empty
  liftEffect $ Cache <$> Ref.new { state: Starting, changed }

refresh :: String -> Redis.Config -> Number -> Aff State
refresh url redis cutoffUnix = do
  let
    timings = parTraverse (loadWindow url cutoffUnix) [ 300.0, 3600.0, 86400.0 ]
    groups = attempt (Redis.fetchErrors redis) >>= case _ of
      Right result -> pure result
      Left _ -> do
        liftEffect $ log "Error counts unavailable from Redis."
        pure { errors: [], gap: true }
    assemble summaries { errors, gap } =
      { cutoffUnix, windows: map _.window summaries, stale: false, samplesUnavailable: gap, errors, errorsIncomplete: gap
      , gauges: foldMap _.gauges summaries, gaugesIncomplete: any _.gaugesIncomplete summaries
      }
  snapshot <- sequential (assemble <$> parallel timings <*> parallel groups)
  Current snapshot <$> encode msgSnapshot snapshot

stale :: State -> Aff State
stale (Current snapshot bytes)
  | snapshot.stale = pure (Current snapshot bytes)
  | otherwise = do
      let previous = snapshot { stale = true }
      Current previous <$> encode msgSnapshot previous
stale _ = pure Unavailable

refreshLoop :: String -> Redis.Config -> Cache -> Aff Unit
refreshLoop url redis (Cache cache) = loop 0.0
  where
  loop previous = do
    -- Leave seven seconds for writes and VictoriaMetrics visibility.
    cutoff <- liftEffect $ slot <<< (_ - 7.0) <$> epoch
    when (cutoff > previous) do
      last <- liftEffect (Ref.read cache)
      state <- attempt (refresh url redis cutoff) >>= case _ of
        Right result -> pure result
        Left _ -> do
          liftEffect $ log "Metrics read failed. Retaining the last successful snapshot."
          stale last.state
      changed <- AVar.empty
      liftEffect $ Ref.write { state, changed } cache
      AVar.put unit last.changed
    delay (Milliseconds 250.0)
    loop cutoff

value :: State -> Aff (Maybe Uint8Array)
value (Current snapshot bytes) = do
  time <- liftEffect epoch
  if not snapshot.stale && time >= snapshot.cutoffUnix + 30.0
    then Just <$> encode msgSnapshot (snapshot { stale = true })
    else pure (Just bytes)
value _ = pure Nothing

current :: Cache -> Aff (Maybe Uint8Array)
current (Cache cache) = liftEffect (Ref.read cache) >>= value <<< _.state

-- A slow stream waits on the notification from its last read. Once notified
-- it fetches the latest value, without retaining intervening snapshots.
subscribe :: Cache -> Effect (Aff (Maybe Uint8Array))
subscribe (Cache cache) = do
  previous <- Ref.new Nothing
  let
    next = do
      liftEffect (Ref.read previous) >>= case _ of
        Nothing -> pure unit
        Just signal -> AVar.read signal
      { state, changed } <- liftEffect (Ref.read cache)
      liftEffect (Ref.write (Just changed) previous)
      case state of
        Starting -> next
        _ -> value state
  pure next
