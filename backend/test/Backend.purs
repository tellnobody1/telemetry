module Test.Backend (verify) where

import Prelude

import Connect.Envelope (frame)
import Connect.Server (timeoutMillis)
import Data.Foldable (for_)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import Http (endStream, validEnvelope)
import Proto.Uint8Array (Uint8Array, fromArray)
import Proto.Uint8Array as Bytes
import Proto.Utf8 as Utf8
import Test.Aggregate as Aggregate
import Test.Metrics as Metrics
import Test.Redis as Redis
import Test.Report as Report

checkStream :: Effect Unit
checkStream = do
  for_ [ [], [ 0, 0, 0, 0 ], [ 0, 0, 0, 0, 1 ], [ 1, 0, 0, 0, 0 ], [ 2, 0, 0, 0, 0 ]
       , [ 0, 0, 0, 0, 1, 8 ], [ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 ]
       ] \bad -> when (validEnvelope (fromArray bad)) (throw "Invalid Connect envelope accepted")
  unless (validEnvelope (frame (fromArray []))) (throw "Empty request rejected")
  for_ [ "", "-1", "+1", "1.5", "10000000000" ] \bad ->
    when (timeoutMillis bad /= Nothing) (throw "Invalid deadline accepted")
  let
    bytes = endStream "unavailable"
    size = Bytes.length bytes
  unless (Bytes.slice bytes 0 5 == fromArray [ 2, 0, 0, 0, size - 5 ]
    && Utf8.toString (Bytes.slice bytes 5 size) == "{\"error\":{\"code\":\"unavailable\"}}")
    (throw "Incorrect Connect end stream")

verify :: Uint8Array -> Uint8Array -> Effect Unit
verify fixture gauge = do
  Report.verify fixture gauge
  Aggregate.verify
  Metrics.verify
  Redis.verify
  checkStream
  log "Collector passed wire, histogram, gauge, coverage, Redis and Connect checks"
