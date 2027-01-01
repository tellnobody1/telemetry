module Test.Redis (verify) where

import Prelude
import Data.Either (Either(..), isLeft)
import Data.Foldable (for_)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Exception (throw)
import Redis (decodeGroup)

verify :: Effect Unit
verify = do
  let
    decode = decodeGroup "telemetry:error:svc:one|read.timeout"
    sample = Just "[\"Timeout\",\"\",\"调用\\r\\n\"]"
    row = [ Just "9007199254740993", Just "10", Just "18000000", sample ]
    expected =
      { service: "svc:one", groupId: "read.timeout", count: "9007199254740993"
      , firstUnix: 10.0, lastUnix: 18000000.0, sampleUnix: 18000000.0
      , exceptionType: "Timeout", exceptionMessage: "", frames: [ "调用\r\n" ]
      }
  unless (decode row == Right (Just expected)) (throw "Incorrect Redis error group")
  unless (decode [ Nothing, Nothing, Nothing, Nothing ] == Right Nothing)
    (throw "Expired hash became an error")
  for_
    [ [ Just "1", Nothing, Nothing, Nothing ]
    , [ Just "2", Just "3", Just "2", sample ]
    , [ Just "0", Just "1", Just "2", sample ]
    , [ Just "2e5", Just "1", Just "2", sample ]
    , [ Just "2", Just "1s", Just "2", sample ]
    , [ Just "2", Just "1", Just "2", Just "[\"Timeout\"]" ]
    ] \fields -> unless (isLeft (decode fields)) (throw "Invalid Redis hash accepted")
