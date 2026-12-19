-- | Positive dimensions and nonnegative contextual indices.
--
-- Construction and access are pure. Window-link indices and pane indices
-- have distinct types; neither substitutes for an entity ID. A constructor
-- checks the mathematical domain, while command-specific limits belong at
-- the operation boundary. Use 'mkDimension', 'mkWindowIndex' and 'mkPaneIndex'
-- to validate input; their accessors return mathematical integers. Entity
-- identifiers belong to "LibTmux.Id".
--
-- >>> fmap dimensionValue (mkDimension 120)
-- Right 120
-- >>> mkDimension 0
-- Left (NonPositiveDimension 0)
module LibTmux.Value
  ( -- * Checked types
    Dimension
  , WindowIndex
  , PaneIndex
    -- * Absolute and relative resize requests
  , Resize (..)
  , ResizeDirection (..)
    -- * Validate input
  , ValueError (..)
  , mkDimension
  , mkWindowIndex
  , mkPaneIndex
  , mkDimensionInt
  , mkWindowIndexInt
  , mkPaneIndexInt
    -- * Read numeric values
  , dimensionValue
  , windowIndexValue
  , paneIndexValue
  , dimensionInt
  , windowIndexInt
  , paneIndexInt
  ) where

import Control.DeepSeq (NFData)

-- | Positive cells, constructed with 'mkDimension'. Command and field limits
-- are checked separately. Compare dimensions directly or use 'dimensionValue'
-- with an integer literal.
newtype Dimension = Dimension Integer
  deriving stock (Eq, Ord, Show)
  deriving newtype (NFData)

-- | Request a positive absolute width, height, or both in cells. Every request
-- contains at least one checked 'Dimension'; there is no empty/native-default
-- request. 'LibTmux.Server.resizePane' and 'LibTmux.Server.resizeWindow' check
-- every supplied axis against their 10000-cell limit before dispatch.
-- Native layout constraints can clamp the eventual geometry.
data Resize
  = ResizeWidth !Dimension -- ^ Request width; retain the native height.
  | ResizeHeight !Dimension -- ^ Request height; retain the native width.
  | ResizeBoth !Dimension !Dimension -- ^ Request width followed by height.
  deriving stock (Eq, Show)

-- | Direction for relative pane resizing.
data ResizeDirection
  = ResizeUp
  | ResizeDown
  | ResizeLeft
  | ResizeRight
  deriving stock (Eq, Show)

-- | Nonnegative index of a window link within a session, not a physical window ID.
-- Construct with 'mkWindowIndex'; read with 'windowIndexValue'.
newtype WindowIndex = WindowIndex Integer
  deriving stock (Eq, Ord, Show)
  deriving newtype (NFData)

-- | Nonnegative pane index within a window, not a pane ID.
-- Construct with 'mkPaneIndex'; read with 'paneIndexValue'.
newtype PaneIndex = PaneIndex Integer
  deriving stock (Eq, Ord, Show)
  deriving newtype (NFData)

-- | A scalar outside its mathematical domain.
data ValueError
  = NonPositiveDimension !Integer -- ^ The supplied dimension was zero or negative.
  | NegativeIndex !Integer -- ^ The supplied contextual index was negative.
  deriving stock (Eq, Show)

-- | Construct a positive dimension without applying a command-specific maximum.
mkDimension :: Integer -> Either ValueError Dimension
mkDimension value
  | value > 0 = Right (Dimension value)
  | otherwise = Left (NonPositiveDimension value)

-- | Construct a nonnegative window-link index.
mkWindowIndex :: Integer -> Either ValueError WindowIndex
mkWindowIndex value
  | value >= 0 = Right (WindowIndex value)
  | otherwise = Left (NegativeIndex value)

-- | Construct a nonnegative pane index.
mkPaneIndex :: Integer -> Either ValueError PaneIndex
mkPaneIndex value
  | value >= 0 = Right (PaneIndex value)
  | otherwise = Left (NegativeIndex value)

-- | Read a dimension as a mathematical integer, without narrowing conversion.
dimensionValue :: Dimension -> Integer
dimensionValue (Dimension value) = value

-- | Read a window-link index as a mathematical integer.
windowIndexValue :: WindowIndex -> Integer
windowIndexValue (WindowIndex value) = value

-- | Read a pane index as a mathematical integer.
paneIndexValue :: PaneIndex -> Integer
paneIndexValue (PaneIndex value) = value

-- | Construct a positive dimension from a machine 'Int'.
mkDimensionInt :: Int -> Either ValueError Dimension
mkDimensionInt = mkDimension . toInteger

-- | Construct a nonnegative window-link index from a machine 'Int'.
mkWindowIndexInt :: Int -> Either ValueError WindowIndex
mkWindowIndexInt = mkWindowIndex . toInteger

-- | Construct a nonnegative pane index from a machine 'Int'.
mkPaneIndexInt :: Int -> Either ValueError PaneIndex
mkPaneIndexInt = mkPaneIndex . toInteger

-- | Read a dimension as 'Int' when it fits the platform range.
dimensionInt :: Dimension -> Maybe Int
dimensionInt = toBoundedInt . dimensionValue

-- | Read a window-link index as 'Int' when it fits the platform range.
windowIndexInt :: WindowIndex -> Maybe Int
windowIndexInt = toBoundedInt . windowIndexValue

-- | Read a pane index as 'Int' when it fits the platform range.
paneIndexInt :: PaneIndex -> Maybe Int
paneIndexInt = toBoundedInt . paneIndexValue

toBoundedInt :: Integer -> Maybe Int
toBoundedInt value
  | value >= toInteger (minBound :: Int) && value <= toInteger (maxBound :: Int) =
      Just (fromInteger value)
  | otherwise = Nothing
