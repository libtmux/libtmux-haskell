module QueryProperties (tests) where

import Data.Text (Text)
import Data.Text qualified as Text
import LibTmux.Id qualified as Id
import LibTmux.Internal.Field qualified as F
import LibTmux.Internal.Graph qualified as G
import LibTmux.Internal.Query qualified as Query
import LibTmux.Value qualified as V
import QueryFixture qualified as Fixture
import System.OsString.Posix qualified as Os
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.QuickCheck qualified as Q

data Predicate
  = Active Bool | WidthAtLeast Integer | TitleContains Text
  | All [Predicate] | Any [Predicate] | Not Predicate
  deriving stock Show

tests :: TestTree
tests = testGroup "query properties"
  [ Q.testProperty "typed query agrees with independent native predicates" $
      Q.checkCoverage $ Q.forAllShrink (generatePredicate 4) shrinkPredicate $ \predicate ->
        Q.cover 20 (compound predicate) "compound" $
        case Fixture.snapshot of
          Left problem -> Q.counterexample problem False
          Right snapshot ->
            Query.runQuery snapshot (Query.matching (typed predicate) Query.panes)
              Q.=== Right (filter (native predicate) (G.graphPanes (G.entities snapshot)))

  , Q.testProperty "linksForWindow index matches linear scan in order and multiplicity" $
      case Fixture.snapshot of
        Left problem -> Q.property (Q.counterexample problem False)
        Right snapshot ->
          let graph = G.entities snapshot
              wins = G.graphWindows graph
          in Q.forAll (Q.elements wins) $ \win ->
            let indexed = G.linksForWindow graph win.ref
                scanned = Right [link | link <- G.graphLinks graph, link.window == win.ref]
            in Q.cover 30 (either (const False) (\rows -> length rows >= 2) indexed) "multiple-links" $
              indexed Q.=== scanned

  , Q.testProperty "clientsForSession index matches linear scan in order and multiplicity" $
      case multiClientSnapshot of
        Left problem -> Q.property (Q.counterexample problem False)
        Right snapshot ->
          let sess = G.graphSessions (G.entities snapshot)
          in Q.forAll (Q.elements sess) $ \s ->
            let indexed = G.clientsForSession snapshot s.ref
                scanned = [c | c <- G.clients snapshot, Just a <- [c.attachment], a.session.ref == s.ref]
            in Q.cover 30 (length indexed >= 2) "multiple-clients" $
              indexed Q.=== scanned
  ]

multiClientSnapshot :: Either String G.Snapshot
multiClientSnapshot = do
  base <- Fixture.snapshot
  let graph = G.entities base
      info = G.serverInfo base
  sid0 <- either (Left . show) Right (Id.parseSessionId "$0")
  sid1 <- either (Left . show) Right (Id.parseSessionId "$1")
  wid0 <- either (Left . show) Right (Id.parseWindowId "@0")
  wid1 <- either (Left . show) Right (Id.parseWindowId "@1")
  pid0 <- either (Left . show) Right (Id.parsePaneId "%0")
  pid2 <- either (Left . show) Right (Id.parsePaneId "%2")
  idx0 <- either (Left . show) Right (V.mkWindowIndex 0)
  idx2 <- either (Left . show) Right (V.mkWindowIndex 2)
  let mk name pid sid wid idx pane =
        G.ClientInput (Os.fromBytestring name) pid Nothing sid wid idx pane 120 Nothing
      clients =
        [ mk "dup" 20 sid0 wid0 idx0 pid0
        , mk "dup" 5 sid0 wid0 idx0 pid0
        , mk "alpha" 30 sid0 wid0 idx0 pid0
        , mk "beta" 40 sid1 wid1 idx2 pid2
        ]
  either (Left . show) Right (G.assembleSnapshot info graph clients)

generatePredicate :: Int -> Q.Gen Predicate
generatePredicate depth
  | depth <= 0 = leaf
  | otherwise = Q.frequency
      [ (5, leaf)
      , (1, Not <$> child)
      , (2, All <$> children)
      , (2, Any <$> children)
      ]
  where
    child = generatePredicate (depth - 1)
    children = Q.chooseInt (0, 3) >>= \size -> Q.vectorOf size child
    leaf = Q.oneof
      [ Active <$> Q.arbitrary
      , WidthAtLeast <$> Q.elements [-1, 0, 80, 120, 160, 10 ^ (100 :: Int)]
      , TitleContains <$> Q.elements ["", "other", "\233", "e\769", "missing"]
      ]

shrinkPredicate :: Predicate -> [Predicate]
shrinkPredicate = \case
  Active _ -> []
  WidthAtLeast value -> WidthAtLeast <$> Q.shrink value
  TitleContains value -> TitleContains . Text.pack <$> Q.shrink (Text.unpack value)
  All values -> values <> map All (Q.shrinkList shrinkPredicate values)
  Any values -> values <> map Any (Q.shrinkList shrinkPredicate values)
  Not value -> value : map Not (shrinkPredicate value)

compound :: Predicate -> Bool
compound = \case All _ -> True; Any _ -> True; Not _ -> True; _ -> False

typed :: Predicate -> Query.Expr G.Pane
typed = \case
  Active value -> Query.eq F.PaneActive value
  WidthAtLeast value -> Query.dimensionAtLeast F.PaneWidth value
  TitleContains value -> Query.contains F.PaneTitle value
  All values -> Query.allOf (map typed values)
  Any values -> Query.anyOf (map typed values)
  Not value -> Query.not_ (typed value)

native :: Predicate -> G.Pane -> Bool
native predicate pane = case predicate of
  Active value -> pane.active == value
  WidthAtLeast value -> V.dimensionValue pane.width >= value
  TitleContains value -> value `Text.isInfixOf` pane.title
  All values -> all (\value -> native value pane) values
  Any values -> any (\value -> native value pane) values
  Not value -> not (native value pane)
