module Redis (Config, writeErrors, fetchErrors, decodeGroup) where

import Prelude
import Aggregate (Occurrences)
import Control.Parallel (parOneOf, parTraverse)
import Control.Promise (Promise, toAffE)
import Data.Argonaut.Core (Json)
import Data.Argonaut.Decode (class DecodeJson, decodeJson, fromJsonString)
import Data.Argonaut.Encode (toJsonString)
import Data.Array as Array
import Data.Either (Either(..), either, note)
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Number as Number
import Data.Number.Format (toString)
import Data.String (Pattern(..), contains, split, stripPrefix)
import Data.String.CodeUnits (toCharArray)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, Milliseconds(..), attempt, bracket, delay, error, throwError)
import Effect.Class (liftEffect)
import Wire (ErrorGroup)

type Config = { host :: String, port :: Int }

foreign import data Client :: Type
foreign import open :: String -> { connectionTimeout :: Int, autoReconnect :: Boolean } -> Effect Client
foreign import close :: Client -> Effect Unit
foreign import send :: Client -> String -> Array String -> Effect (Promise Json)
foreign import recordScript :: String

-- Bound the whole scan or ordered write, including all pages and batches.
-- Closing this connection also discards commands still awaiting replies.
withClient :: forall a. Config -> (Client -> Aff a) -> Aff a
withClient { host, port } action =
  bracket (liftEffect (open url { connectionTimeout: 3000, autoReconnect: false })) (liftEffect <<< close) \client ->
    parOneOf [ attempt (action client), timeout ] >>= either throwError pure
  where
  address = if contains (Pattern ":") host && not (contains (Pattern "[") host) then "[" <> host <> "]" else host
  url = "redis://" <> address <> ":" <> show port
  timeout = Left (error "Redis timeout") <$ delay (Milliseconds 3000.0)

query :: forall a. DecodeJson a => Client -> String -> Array String -> Aff a
query client command args = do
  reply <- toAffE (send client command args)
  either (const (throwError (error "Invalid Redis response"))) pure (decodeJson reply)

-- Labels cannot contain |, even when service and group names contain colons.
prefix :: String
prefix = "telemetry:error:"

gapKey :: String
gapKey = "telemetry:errors:incomplete"

writeErrors :: Config -> String -> Number -> Map { service :: String, groupId :: String } Occurrences -> Boolean -> Aff Unit
writeErrors config run start groups gap = unless (Map.isEmpty groups && not gap) $
  withClient config \client -> do
    let
      write command args = do
        result <- query client command args
        unless (result == "OK") (throwError (error "Redis write failed"))
      batches entries = unless (Array.null entries) do
        let { before, after } = Array.splitAt 128 entries
        write "EVAL" $ [ recordScript, show (Array.length before) ] <> map key before
          <> [ run, toString start ] <> Array.concatMap fields before
        batches after
    when gap $ write "SET" [ gapKey, "1", "EX", show (31 * 86400) ]
    batches (Map.toUnfoldable groups)
  where
  key (Tuple id _) = prefix <> id.service <> "|" <> id.groupId
  fields (Tuple _ { count, first, last, sample }) =
    [ toString count, toString first, toString last
    , toJsonString ([ sample.exceptionType, sample.exceptionMessage ] <> sample.frames)
    ]

-- Counts stay decimal strings, including totals above JavaScript's safe integer range.
decodeGroup :: String -> Array (Maybe String) -> Either String (Maybe ErrorGroup)
decodeGroup key = case _ of
  -- A group can expire between SCAN and HMGET.
  [ Nothing, Nothing, Nothing, Nothing ] -> Right Nothing
  [ Just count, Just first, Just last, Just sample ] -> do
    unless (digits count && any (_ /= '0') (toCharArray count)) (Left "Invalid error count")
    firstUnix <- timestamp first
    lastUnix <- timestamp last
    when (firstUnix > lastUnix) (Left "Reversed error timestamps")
    name <- note "Invalid error key" (stripPrefix (Pattern prefix) key)
    case split (Pattern "|") name, fromJsonString sample of
      [ service, groupId ], Right values -> case Array.splitAt 2 values of
        { before: [ exceptionType, exceptionMessage ], after: frames } ->
          Right $ Just { service, groupId, count, firstUnix, lastUnix, exceptionType, exceptionMessage, frames, sampleUnix: lastUnix }
        _ -> Left "Missing error sample fields"
      _, _ -> Left "Invalid error key or sample"
  _ -> Left "Incomplete Redis hash"
  where
  digits = all (\c -> c >= '0' && c <= '9') <<< toCharArray
  timestamp text = case Number.fromString text of
    Just n | digits text && n <= 4294967295.0 -> Right n
    _ -> Left "Invalid error timestamp"

fetchErrors :: Config -> Aff { errors :: Array ErrorGroup, gap :: Boolean }
fetchErrors config = withClient config \client -> do
  let
    readGroup key = do
      row <- query client "HMGET" [ key, "count", "first", "last", "sample" ]
      either (throwError <<< error) pure (decodeGroup key row)
    -- SCAN can repeat a key during a resize. Replace the row instead of adding counts.
    insert groups group = Map.insert (Tuple group.service group.groupId) group groups
    page cursor groups = do
      Tuple next keys <- query client "SCAN" [ cursor, "MATCH", prefix <> "*", "COUNT", "256" ]
      -- Bun pipelines concurrent HMGETs over the same connection.
      rows <- parTraverse readGroup keys
      let updated = foldl insert groups (Array.catMaybes rows)
      if next == "0" then pure (Array.fromFoldable updated) else page next updated
  marker <- query client "EXISTS" [ gapKey ]
  unless (marker == 0 || marker == 1) (throwError (error "Invalid Redis coverage marker"))
  errors <- page "0" Map.empty
  pure { errors, gap: marker == 1 }
