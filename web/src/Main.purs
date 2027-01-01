module Main (main) where

import Prelude
import Connect.Client as Connect
import Control.Alt ((<|>))
import Dashboard (LatencyFilter(..), LatencySort(..), initial, received, view)
import Data.Foldable (for_)
import Data.JSDate as Date
import Data.Maybe (Maybe(..), fromMaybe, maybe)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Aff, Milliseconds(..), apathize, delay, error, killFiber, launchAff, launchAff_, parallel, sequential)
import Effect.Class (liftEffect)
import Effect.Exception (catchException)
import Effect.Ref as Ref
import React.Basic.DOM.Client (createRoot, renderRoot)
import React.Basic.Hooks as React
import Web.DOM.NonElementParentNode (getElementById)
import Web.HTML (window)
import Web.HTML.HTMLDocument (toNonElementParentNode)
import Web.HTML.Window (document, localStorage)
import Web.Storage.Storage as Storage
import Wire (Snapshot, watchSnapshots)

subscribe :: (Maybe Snapshot -> Effect Unit) -> Aff Unit
subscribe notify = connect 1000.0
  where
  now = Date.getTime <$> Date.now
  options = Connect.defaultOptions { baseUrl = "." }
  silence = 30000.0
  connect backoff = do
    opened <- liftEffect now
    lastMessage <- liftEffect $ Ref.new Nothing
    let
      stream = Connect.serverStream options watchSnapshots {} \snapshot -> liftEffect do
        timestamp <- now
        Ref.write (Just timestamp) lastMessage
        notify (Just snapshot)
      -- Even an idle collector sends a snapshot every ten seconds.
      watchdog timeout = do
        delay (Milliseconds timeout)
        last <- liftEffect $ fromMaybe opened <$> Ref.read lastMessage
        timestamp <- liftEffect now
        let elapsed = timestamp - last
        when (elapsed >= 0.0 && elapsed < silence) $ watchdog (silence - elapsed)
    -- Cancel the losing fiber, aborting the fetch if the stream goes silent.
    sequential (parallel (apathize stream) <|> parallel (watchdog silence))
    liftEffect $ notify Nothing
    wait <- liftEffect $ maybe backoff (const 1000.0) <$> Ref.read lastMessage
    delay (Milliseconds wait)
    connect (min 10000.0 (wait * 2.0))

themeKey :: String
themeKey = "telemetry.theme"

-- Storage may be blocked or full. The toggle still works for this page.
withStorage :: forall a. a -> (Storage.Storage -> Effect a) -> Effect a
withStorage fallback action =
  catchException (const (pure fallback)) (window >>= localStorage >>= action)

dashboard :: React.Component Boolean
dashboard = React.component "Dashboard" \initialDark -> React.do
  Tuple state update <- React.useState initial
  Tuple dark setDark <- React.useState' initialDark
  Tuple selected select <- React.useState' All
  Tuple sort setSort <- React.useState' ByOperation
  Tuple positiveOnly setPositiveOnly <- React.useState' false
  let
    toggleTheme = do
      setDark (not dark)
      withStorage unit (Storage.setItem themeKey (if dark then "light" else "dark"))
  React.useEffectOnce do
    fiber <- launchAff $ subscribe (update <<< received)
    pure $ launchAff_ $ killFiber (error "Dashboard unmounted") fiber
  pure (view dark toggleTheme { selected, select, sort, setSort } { positiveOnly, setPositiveOnly } state)

main :: Effect Unit
main = do
  doc <- window >>= document
  container <- getElementById "app" (toNonElementParentNode doc)
  for_ container \element -> do
    root <- createRoot element
    app <- dashboard
    theme <- withStorage Nothing (Storage.getItem themeKey)
    renderRoot root (app (theme == Just "dark"))
