module Collector (main) where

import Prelude

import Aggregate (Buffer, Interval, record, seal, slot, startBuffer)
import Control.Promise (Promise, toAffE)
import Data.Either (Either(..), isLeft)
import Data.Int as Int
import Data.Maybe (Maybe(..), fromMaybe, isJust)
import Data.Nullable (Nullable, toMaybe)
import Data.Number.Format (toString)
import Effect (Effect)
import Effect.Aff (Aff, Milliseconds(..), attempt, delay, forkAff, launchAff_, parallel, sequential, supervise)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Effect.Exception (throw)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Effect.Uncurried (EffectFn2, mkEffectFn2)
import Http as Http
import Metrics as Metrics
import Proto.Uint8Array (Uint8Array)
import Redis as Redis
import Report (decodeReport, validLabel)
import Snapshots (epoch)
import Snapshots as Snapshots

foreign import data Socket :: Type
foreign import addressFamily :: String -> Int
foreign import environment :: String -> Effect (Nullable String)
foreign import uuid :: Effect String
foreign import udpSocket ::
  { hostname :: String, port :: Int
  , socket :: { "data" :: EffectFn2 Socket Uint8Array Unit, error :: Effect Unit }
  } -> Effect (Promise Socket)
foreign import close :: Socket -> Effect Unit
foreign import onSignal :: String -> Effect Unit -> Effect Unit

env :: String -> String -> Effect String
env key fallback = fromMaybe fallback <<< toMaybe <$> environment key

port :: String -> String -> Effect Int
port key fallback = do
  raw <- env key fallback
  case Int.fromString raw of
    Just n | between 1 65535 n -> pure n
    _ -> throw ("Invalid port for " <> key)

type Stores = { write :: String, query :: String, redis :: Redis.Config }

connections :: Effect Stores
connections = do
  write <- env "VM_WRITE_URL" "http://127.0.0.1:8428/api/v1/import/prometheus"
  query <- env "VM_QUERY_URL" "http://127.0.0.1:8428/api/v1/query"
  host <- env "REDIS_HOST" "127.0.0.1"
  redisPort <- port "REDIS_PORT" "6380"
  pure { write, query, redis: { host, port: redisPort } }

type Source = { run :: String, labels :: String, stores :: Stores }

-- Each store can fail independently. Only announce closure after the
-- summary is written. Retry the Redis gap marker without queuing events.
publish :: Source -> Number -> Boolean -> Boolean -> Interval -> Aff Boolean
publish { run, labels, stores } start stopping pending batch = do
  let
    end = start + 10.0
    emit = Metrics.point labels end
    status = if stopping then 2.0 else 1.0
    metrics = do
      Metrics.writeMetrics stores.write (Metrics.renderInterval labels end batch)
      Metrics.writeMetrics stores.write (emit "presence" "" status <> emit "closed" "" 1.0)
    errors = Redis.writeErrors stores.redis run start batch.groups (pending || batch.lostErrors > 0.0)
    dropped = batch.lost + batch.lostErrors + batch.lostGauges
    result timings groups = { timings, groups }
  { timings, groups } <- sequential $ result <$> parallel (attempt metrics) <*> parallel (attempt errors)
  liftEffect do
    when (isLeft timings) $ log "Interval write failed. Coverage may be incomplete."
    when (isLeft groups) $ log "Could not update error counts in Redis."
    when (dropped > 0.0 || batch.malformed > 0.0) $
      log ("Dropped at capacity: " <> toString dropped <> ", malformed: " <> toString batch.malformed)
  pure (isLeft groups)

-- Only this loop seals intervals, including idle ones. On shutdown the
-- receive clock stops immediately, even if a previous write is in flight.
writer :: Source -> Ref Buffer -> Ref (Maybe Number) -> Number -> Boolean -> Aff Unit
writer source buffer stopped start pending = do
  stopTime <- liftEffect $ Ref.read stopped
  now <- liftEffect epoch
  let
    end = start + 10.0
    elapsed = fromMaybe now stopTime >= end
    final = isJust stopTime && not elapsed
  if elapsed || final then do
    batch <- liftEffect $ Ref.modify' (seal start) buffer
    gap <- publish source start final pending batch
    unless final $ writer source buffer stopped end gap
  else do
    delay (Milliseconds 100.0)
    writer source buffer stopped start pending

main :: Effect Unit
main = launchAff_ $ supervise do
  hostname <- liftEffect $ env "BIND_ADDR" "127.0.0.1"
  udp <- liftEffect $ port "UDP_PORT" "8125"
  http <- liftEffect $ port "HTTP_PORT" "8080"
  token <- liftEffect $ env "TELEMETRY_PROXY_TOKEN" ""
  node <- liftEffect $ env "COLLECTOR_ID" "local"
  stores <- liftEffect connections
  liftEffect do
    when (addressFamily hostname == 0) $ throw "Expected an IP address for BIND_ADDR"
    unless (validLabel node) $ throw "Invalid COLLECTOR_ID"
  run <- liftEffect $ append (node <> "-") <$> uuid
  born <- liftEffect $ slot <$> epoch
  let labels = Metrics.identity run born
  buffer <- liftEffect $ Ref.new (startBuffer born)
  ready <- liftEffect $ Ref.new true
  stopped <- liftEffect $ Ref.new Nothing
  cache <- Snapshots.create
  let
    receive _ bytes = do
      now <- epoch
      Ref.modify_ (record now (decodeReport bytes)) buffer
  socket <- toAffE $ udpSocket
    { hostname, port: udp, socket: { "data": mkEffectFn2 receive, error: Ref.write false ready } }
  let
    stop = Ref.read stopped >>= case _ of
      Just _ -> pure unit
      Nothing -> do
        Ref.write false ready
        close socket
        now <- epoch
        Ref.write (Just now) stopped
  liftEffect do
    onSignal "SIGINT" stop
    onSignal "SIGTERM" stop
  server <- liftEffect $ Http.start hostname http token cache ready
  attempt (Metrics.writeMetrics stores.write (Metrics.point labels born "presence" "" 1.0)) >>= case _ of
    Left _ -> liftEffect $ log "Could not announce startup to VictoriaMetrics."
    Right _ -> pure unit
  liftEffect $ log ("Collector " <> run <> " on " <> hostname <> " UDP " <> show udp <> ", HTTP " <> show http)
  _ <- forkAff $ Snapshots.refreshLoop stores.query stores.redis cache
  writer { run, labels, stores } buffer stopped born false
  Http.shutdown server
