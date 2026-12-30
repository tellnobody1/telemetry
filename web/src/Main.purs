module Main (main) where

import Prelude
import Connect.Client as Connect
import Control.Monad.Rec.Class (forever)
import Dashboard (initial, received, view)
import Data.Either (Either(..))
import Data.Foldable (for_)
import Data.Maybe (Maybe(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (Milliseconds(..), attempt, delay, error, forkAff, joinFiber, killFiber, launchAff, launchAff_, supervise)
import Effect.Class (liftEffect)
import React.Basic.DOM.Client (createRoot, renderRoot)
import React.Basic.Hooks as React
import Web.DOM.NonElementParentNode (getElementById)
import Web.HTML (window)
import Web.HTML.HTMLDocument (toNonElementParentNode)
import Web.HTML.Window (document)
import Wire (getSnapshot)

dashboard :: React.Component Unit
dashboard = React.component "Dashboard" \_ -> React.do
  Tuple state update <- React.useState initial
  React.useEffectOnce do
    -- Start each interval before the request to avoid drift. Keep one request in flight.
    fiber <- launchAff $ supervise $ forever do
      tick <- forkAff (delay (Milliseconds 10000.0))
      -- Resolve the RPC under the same directory as the dashboard assets.
      response <- attempt (Connect.call (Connect.defaultOptions { baseUrl = ".", timeout = 8000 }) getSnapshot {})
      liftEffect $ update $ received case response of
        Right (Right snapshot) -> Just snapshot
        _ -> Nothing
      joinFiber tick
    pure $ launchAff_ $ killFiber (error "Dashboard unmounted") fiber
  pure (view state)

main :: Effect Unit
main = do
  doc <- window >>= document
  container <- getElementById "app" (toNonElementParentNode doc)
  for_ container \element -> do
    root <- createRoot element
    app <- dashboard
    renderRoot root (app unit)
