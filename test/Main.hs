module Main (main) where

import ErgonomicsTest qualified
import EnvironmentTest qualified
import ErrorTest qualified
import BudgetTest qualified
import SchedulerTest qualified
import FrameTest qualified
import ControlEventTest qualified
import ControlFramesTest qualified
import FieldTest qualified
import RecordTest qualified
import GraphTest qualified
import GraphProperties qualified
import QueryTest qualified
import QueryProperties qualified
import CommandTest qualified
import CreationTest qualified
import VersionProbeTest qualified
import TopologyTest qualified
import CapabilitiesTest qualified
import OptionCatalogueTest qualified
import Test.Tasty (defaultMain, testGroup)

main :: IO ()
main = defaultMain (testGroup "libtmux" [ErgonomicsTest.tests, EnvironmentTest.tests, ErrorTest.tests, CapabilitiesTest.tests, OptionCatalogueTest.tests, SchedulerTest.tests, BudgetTest.tests, FrameTest.tests, ControlFramesTest.tests, ControlEventTest.tests, FieldTest.tests, RecordTest.tests, GraphTest.tests, GraphProperties.tests, TopologyTest.tests, QueryTest.tests, QueryProperties.tests, CommandTest.tests, CreationTest.tests, VersionProbeTest.tests])
