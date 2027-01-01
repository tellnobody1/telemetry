module Test.Report (verify) where

import Prelude
import Data.Array as Array
import Data.Foldable (for_)
import Data.Maybe (Maybe(..))
import Data.String.CodeUnits as String
import Effect (Effect)
import Effect.Exception (throw)
import Proto.Encode as Encode
import Proto.Message (encode)
import Proto.Uint8Array (Uint8Array, concatAll, fromArray)
import Proto.Uint8Array as Bytes
import Report (decodeReport, validLabel, validRequest)
import Wire (ReportPayload(..), msgReport)

verify :: Uint8Array -> Uint8Array -> Effect Unit
verify fixture gaugeFixture = do
  let
    check ok problem = unless ok (throw problem)
    reject bytes = check (decodeReport bytes == Nothing) "Accepted invalid report"
    appendToFixture bytes = concatAll [ fixture, fromArray bytes ]
    padded size = concatAll [ fixture, fromArray [ 42 ], Encode.bytes (Bytes.newUint8Array (size - Bytes.length fixture - 3)) ]
    expected = { service: "foo", payload: ReportTiming { operation: "bar", durationUs: 2026.0 } }
    unknown = fromArray
      [ 160, 1, 144, 78, 169, 1, 0, 1, 2, 3, 4, 5, 6, 7
      , 178, 1, 0, 189, 1, 0, 1, 2, 3
      ]
    nested tag body = concatAll
      [ fromArray [ 10 ], Encode.string "foo", fromArray [ tag ], Encode.bytes (concatAll body) ]
    timing extra = nested 18 [ fromArray [ 10 ], Encode.string "bar", fromArray extra ]
    gauge extra = nested 34 [ fromArray [ 10 ], Encode.string "active", fromArray extra ]
    failure extra = nested 26
      [ fromArray [ 10 ], Encode.string "group", fromArray [ 18 ], Encode.string "Timeout", fromArray extra ]
  check (decodeReport (concatAll [ fixture, unknown ]) == Just expected) "Protoc timing or unknown fields"
  check (decodeReport gaugeFixture == Just { service: "api", payload: ReportGauge { name: "active", value: 0.0 } })
    "Protoc gauge with explicit zero"
  check (decodeReport (padded 1200) == Just expected) "Rejected a 1,200-byte packet"
  check (decodeReport (timing [ 16, 234, 15, 24, 0 ]) == Just expected) "Unknown nested field"
  check (validRequest unknown && validRequest (fromArray [])) "Rejected a valid snapshot request"
  check (validRequest (fromArray [ 8, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1 ])) "Unknown uint64"
  for_ [ [ 0 ], [ 8, 128 ], [ 9, 1 ], [ 10, 1 ], [ 11 ], [ 13, 1 ]
       , [ 8, 255, 255, 255, 255, 255, 255, 255, 255, 255, 2 ]
       , [ 128, 128, 128, 128, 16, 0 ]
       ] \bad -> check (not (validRequest (fromArray bad))) "Malformed snapshot request"
  for_ [ fromArray []
       , Bytes.slice fixture 0 (Bytes.length fixture - 1)
       , appendToFixture [ 26, 0 ]
       , appendToFixture [ 34, 5, 10, 1, 65, 16, 0 ]
       , gauge []
       , gauge [ 16, 1, 16, 2 ]
       , gauge [ 16, 128, 128, 128, 128, 16 ]
       , appendToFixture [ 10, 1, 65 ]
       , appendToFixture [ 8, 1 ]
       , concatAll [ fixture, fixture ]
       , padded 1201
       , timing []
       , timing [ 16, 1, 16, 2 ]
       , timing [ 16, 128, 128, 128, 128, 16 ]
       , failure []
       , failure [ 26, 1, 255 ]
       , failure [ 26, 0, 34, 0, 34, 0, 34, 0, 34, 0 ]
       ] reject
  check (validLabel "aZ0-./:_" && validLabel (String.fromCharArray (Array.replicate 96 'x'))) "Label alphabet"
  for_ [ "", "foo|bar", "bad\"label", "é", String.fromCharArray (Array.replicate 97 'x') ] \label ->
    check (not (validLabel label)) "Accepted invalid label"
  let
    sample = { groupId: "read.timeout", exceptionType: "Timeout", exceptionMessage: "", frames: [ "pay", "调用", "attempt" ] }
    report = { service: "api", payload: ReportFailure sample }
  for_ [ report, expected { payload = ReportTiming { operation: "op", durationUs: 0.0 } }
       , expected { payload = ReportTiming { operation: "op", durationUs: 4294967295.0 } }
       , expected { payload = ReportGauge { name: "active", value: 4294967295.0 } }
       ] \item -> do
    encoded <- encode msgReport item
    check (decodeReport encoded == Just item) "Explicit scalar or UTF-8 round trip"
  for_ [ report { service = "bad\"label" }, report { payload = ReportFailure (sample { exceptionType = "" }) }
       , report { payload = ReportGauge { name: "bad name", value: 0.0 } } ]
    \item -> encode msgReport item >>= reject
