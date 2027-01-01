module Http (Server, start, shutdown, validEnvelope, endStream) where

import Prelude

import Connect (ServerStreamMethod(..))
import Connect.Envelope (frame)
import Connect.Http (Request, Response, mediaType, readHeader)
import Connect.Server (timeoutMillis)
import Control.Parallel (parOneOf)
import Control.Promise (Promise, fromAff, toAffE)
import Data.Argonaut.Encode (toJsonString)
import Data.Either (Either(..))
import Data.Maybe (Maybe(..), fromMaybe, maybe)
import Data.Nullable (toMaybe)
import Data.String (toLower)
import Data.Traversable (traverse)
import Effect (Effect)
import Effect.AVar as Signal
import Effect.Aff (Aff, Milliseconds(..), attempt, delay)
import Effect.Aff.AVar as AVar
import Effect.Class (liftEffect)
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Effect.Uncurried (EffectFn1, mkEffectFn1)
import Proto.Uint8Array (Uint8Array)
import Proto.Uint8Array as Bytes
import Proto.Utf8 as Utf8
import Report (validRequest)
import Snapshots (Cache, current, subscribe)
import Wire (getSnapshot, watchSnapshots)

foreign import data Server :: Type
foreign import data Controller :: Type

type Options = { status :: Int, headers :: { "Content-Type" :: String, "Cache-Control" :: String } }

foreign import serve ::
  { hostname :: String, port :: Int, idleTimeout :: Int, maxRequestBodySize :: Int, development :: Boolean
  , fetch :: EffectFn1 Request (Promise Response)
  } -> Effect Server
foreign import stop :: Server -> Effect (Promise Unit)
foreign import method :: Request -> Effect String
foreign import path :: Request -> Effect String
foreign import body :: Request -> Effect (Promise Uint8Array)
foreign import file :: String -> Effect (Promise Uint8Array)
foreign import response :: Uint8Array -> Options -> Effect Response
foreign import monotonic :: Effect Number
foreign import streaming ::
  { pull :: EffectFn1 Controller (Promise Unit), cancel :: Effect Unit } -> Options -> Effect Response
foreign import enqueue :: Controller -> Uint8Array -> Effect Unit
foreign import close :: Controller -> Effect Unit

options :: Int -> String -> Options
options status mime = { status, headers: { "Content-Type": mime, "Cache-Control": "no-store" } }

text :: String -> Uint8Array
text s = Utf8.toUint8Array s (Utf8.numOfBytes s)

reply :: Int -> String -> Uint8Array -> Aff Response
reply status mime bytes = liftEffect $ response bytes (options status mime)

empty :: Int -> Aff Response
empty status = reply status "text/plain" (text "")

asset :: String -> String -> Aff Response
asset mime name = attempt (toAffE (file ("web/dist/" <> name))) >>= case _ of
  Left _ -> empty 404
  Right bytes -> reply 200 mime bytes

-- Exactly one uncompressed Connect message, independent of HTTP chunks.
validEnvelope :: Uint8Array -> Boolean
validEnvelope bytes =
  let
    size = Bytes.length bytes
    payload = Bytes.slice bytes 5 size
  in size >= 5 && size <= 1205 && frame payload == bytes && validRequest payload

-- The terminal envelope carries JSON even when the messages are protobuf.
endStream :: String -> Uint8Array
endStream code =
  let framed = frame (text (toJsonString { error: { code } }))
  in Bytes.concatAll [ Bytes.fromArray [ 2 ], Bytes.slice framed 1 (Bytes.length framed) ]

streamType :: String
streamType = "application/connect+proto"

data Read = Message Uint8Array | End String | Cancelled

-- The stream requests one value at a time. Disconnect and deadline both
-- cancel the pending cache read, including while waiting for startup.
watch :: Cache -> Maybe Number -> Aff Response
watch cache timeout = liftEffect do
  next <- subscribe cache
  cancelled <- Signal.empty
  startTime <- monotonic
  let
    readNext = attempt next >>= case _ of
      Left _ -> pure (End "internal")
      Right Nothing -> pure (End "unavailable")
      Right (Just bytes) -> pure (Message bytes)
    wait = parOneOf [ AVar.read cancelled $> Cancelled, readNext ]
    timedRead = case timeout of
      Nothing -> wait
      Just ms -> do
        now <- liftEffect monotonic
        let
          remaining = startTime + ms - now
          expired = End "deadline_exceeded"
        if remaining <= 0.0 then pure expired
        else parOneOf [ wait, delay (Milliseconds remaining) $> expired ]
    pull controller = fromAff do
      result <- timedRead
      liftEffect case result of
        Cancelled -> pure unit
        End code -> enqueue controller (endStream code) *> close controller
        Message bytes -> enqueue controller (frame bytes)
    cancel = void (Signal.tryPut unit cancelled)
  streaming { pull: mkEffectFn1 pull, cancel } (options 200 streamType)

header :: Request -> String -> Effect (Maybe String)
header request name = toMaybe <$> readHeader request name

stream :: Cache -> Request -> Aff Response
stream cache request = do
  let failWith = reply 200 streamType <<< endStream
  mime <- liftEffect $ maybe "" mediaType <$> header request "content-type"
  coding <- liftEffect $ maybe "identity" toLower <$> header request "connect-content-encoding"
  version <- liftEffect $ fromMaybe "1" <$> header request "connect-protocol-version"
  timeout <- liftEffect $ traverse timeoutMillis <$> header request "connect-timeout-ms"
  if mime /= streamType then empty 415
  else if coding /= "identity" then failWith "unimplemented"
  else do
    bytes <- toAffE (body request)
    case timeout of
      _ | version /= "1" || not (validEnvelope bytes) -> failWith "invalid_argument"
      Nothing -> failWith "invalid_argument"
      Just (Just 0.0) -> failWith "deadline_exceeded"
      Just ms -> watch cache ms

route :: String -> Cache -> Ref Boolean -> Request -> Aff Response
route token cache ready request = do
  verb <- liftEffect $ method request
  target <- liftEffect $ path request
  provided <- liftEffect $ header request "x-telemetry-proxy-token"
  let ServerStreamMethod watchMethod = watchSnapshots
  case verb, target of
    "GET", "/ready" -> do
      listening <- liftEffect (Ref.read ready)
      if listening then reply 200 "text/plain" (text "ready") else empty 500
    _, _ | token /= "" && provided /= Just token -> empty 404
    "GET", "/" -> asset "text/html; charset=utf-8" "index.html"
    "GET", "/app.js" -> asset "text/javascript; charset=utf-8" "app.js"
    "GET", "/app.css" -> asset "text/css; charset=utf-8" "app.css"
    "POST", _ | target == watchMethod.path -> stream cache request
    "POST", _ | target == getSnapshot.path -> do
      mime <- liftEffect $ header request "content-type"
      bytes <- toAffE (body request)
      if mime /= Just "application/proto" || not (validRequest bytes) then empty 400
      else current cache >>= maybe (empty 500) (reply 200 "application/proto")
    _, _ -> empty 404

start :: String -> Int -> String -> Cache -> Ref Boolean -> Effect Server
start hostname port token cache ready = serve
  { hostname, port, idleTimeout: 30, maxRequestBodySize: 65536, development: false
  , fetch: mkEffectFn1 (fromAff <<< route token cache ready)
  }

shutdown :: Server -> Aff Unit
shutdown = toAffE <<< stop
