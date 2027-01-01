module Report (decodeReport, validLabel, validRequest) where

import Prelude
import Control.Alternative (guard)
import Control.Monad.Rec.Class (Step(..), loop2, tailRecM2)
import Data.Array as Array
import Data.Either (hush)
import Data.Int as Int
import Data.Maybe (Maybe(..), isJust)
import Data.String.CodeUnits as String
import Data.Traversable (traverse)
import Proto.Decode as Decode
import Proto.Message (Encoder, byteString, string, uint32)
import Proto.Uint8Array (Uint8Array)
import Proto.Uint8Array as Bytes
import Wire (Failure, Report, ReportPayload(..), Timing)

validLabel :: String -> Boolean
validLabel text = size > 0 && size <= 96 && String.countPrefix allowed text == size
  where
  size = String.length text
  allowed c = between 'a' 'z' c || between 'A' 'Z' c || between '0' '9' c
    || c == '-' || c == '.' || c == '/' || c == ':' || c == '_'

-- Unlike the generated decoder, the collector accepts unknown fields and
-- rejects duplicate singular fields. Index known fields by offset, checking
-- the framing of every field we skip.
type Field = { number :: Int, wire :: Int, pos :: Int }

fields :: Int -> Int -> Uint8Array -> Maybe (Array Field)
fields lastKnown limit bytes = do
  guard (size <= 1200)
  tailRecM2 walk 0 []
  where
  size = Bytes.length bytes
  walk start acc
    | start == size = Just (Done acc)
    | otherwise = do
        { pos, val } <- hush (uint32.read bytes start)
        let
          number = Int.floor (val / 8.0)
          wire = Int.floor (val - Int.toNumber number * 8.0)
        guard (number > 0)
        next <- case wire of
          0 -> do
            scalar <- hush (Decode.signedVarint64 bytes pos)
            -- Only one bit fits in the tenth byte of a 64-bit varint.
            when (scalar.pos - pos == 10) do
              last <- hush (Bytes.index bytes (scalar.pos - 1))
              guard (last <= 1)
            pure scalar.pos
          1 -> pure (pos + 8)
          2 -> _.pos <$> hush (byteString.read bytes pos)
          5 -> pure (pos + 4)
          _ -> Nothing
        guard (next <= size)
        if number > lastKnown then pure (loop2 next acc)
        else do
          guard (Array.length acc < limit)
          pure (loop2 next (Array.snoc acc { number, wire, pos }))

at :: Int -> Array Field -> Array Field
at n = Array.filter (\field -> field.number == n)

value :: forall a r. Encoder a r -> Uint8Array -> Field -> Maybe a
value codec bytes field = do
  guard (field.wire == codec.wire)
  _.val <$> hush (codec.read bytes field.pos)

required :: forall a r. Encoder a r -> Uint8Array -> Array Field -> Int -> Maybe a
required codec bytes input n = case at n input of
  [ field ] -> value codec bytes field
  _ -> Nothing

label :: Uint8Array -> Array Field -> Maybe String
label bytes input = do
  text <- required string bytes input 1
  guard (validLabel text)
  pure text

timing :: Uint8Array -> Maybe Timing
timing bytes = do
  input <- fields 2 2 bytes
  operation <- label bytes input
  durationUs <- required uint32 bytes input 2
  pure { operation, durationUs }

failure :: Uint8Array -> Maybe Failure
failure bytes = do
  -- Three required singular fields leave room for up to three frames.
  input <- fields 4 (3 + 3) bytes
  groupId <- label bytes input
  exceptionType <- required string bytes input 2
  guard (exceptionType /= "")
  exceptionMessage <- required string bytes input 3
  frames <- traverse (value string bytes) (at 4 input)
  pure { groupId, exceptionType, exceptionMessage, frames }

decodeReport :: Uint8Array -> Maybe Report
decodeReport packet = do
  input <- fields 3 2 packet
  service <- label packet input
  payload <- case at 2 input, at 3 input of
    [ field ], [] -> ReportTiming <$> (value byteString packet field >>= timing)
    [], [ field ] -> ReportFailure <$> (value byteString packet field >>= failure)
    _, _ -> Nothing
  pure { service, payload }

validRequest :: Uint8Array -> Boolean
validRequest = isJust <<< fields 0 0
