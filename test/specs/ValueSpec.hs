module ValueSpec (spec) where

import LibTmux.Value
import Test.Hspec

spec :: Spec
spec = describe "checked scalar domains" $ do
  it "rejects nonpositive dimensions without narrowing integers" $ do
    mkDimension 0 `shouldBe` Left (NonPositiveDimension 0)
    mkDimension (-1) `shouldBe` Left (NonPositiveDimension (-1))
    fmap dimensionValue (mkDimension 1) `shouldBe` Right 1
    fmap dimensionValue (mkDimension (2 ^ (64 :: Int))) `shouldBe` Right (2 ^ (64 :: Int))
  it "admits zero indices and rejects negatives" $ do
    mkWindowIndex (-1) `shouldBe` Left (NegativeIndex (-1))
    mkPaneIndex (-1) `shouldBe` Left (NegativeIndex (-1))
    fmap windowIndexValue (mkWindowIndex 0) `shouldBe` Right 0
    fmap paneIndexValue (mkPaneIndex 0) `shouldBe` Right 0
  it "supports checked Int interop without narrowing overflow" $ do
    fmap dimensionInt (mkDimensionInt 42) `shouldBe` Right (Just 42)
    mkDimensionInt 0 `shouldBe` Left (NonPositiveDimension 0)
    fmap windowIndexInt (mkWindowIndexInt 3) `shouldBe` Right (Just 3)
    mkWindowIndexInt (-2) `shouldBe` Left (NegativeIndex (-2))
    fmap paneIndexInt (mkPaneIndexInt 0) `shouldBe` Right (Just 0)
    mkPaneIndexInt (-1) `shouldBe` Left (NegativeIndex (-1))
    let huge = toInteger (maxBound :: Int) + 1
    fmap dimensionInt (mkDimension huge) `shouldBe` Right Nothing
    fmap windowIndexInt (mkWindowIndex huge) `shouldBe` Right Nothing
    fmap paneIndexInt (mkPaneIndex huge) `shouldBe` Right Nothing
