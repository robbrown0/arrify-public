import unittest
from ci_simulator import select_device

RUNTIME='com.apple.CoreSimulator.SimRuntime.iOS-27-2'
OLD='com.apple.CoreSimulator.SimRuntime.iOS-27-0'
def device(name,udid,available=True):
    return dict(name=name,udid=udid,isAvailable=available)

class SimulatorSelectionTests(unittest.TestCase):
    def test_exact_runtime_wins_over_earlier_matching_device(self):
        payload={'devices':{OLD:[device('iPhone 17','old')],RUNTIME:[device('iPhone 17','new')]}}
        self.assertEqual(select_device(payload,'iPhone',RUNTIME)['udid'],'new')
    def test_missing_runtime_never_falls_back(self):
        with self.assertRaisesRegex(ValueError,'refusing fallback'):
            select_device({'devices':{OLD:[device('iPhone 17','old')]}},'iPhone',RUNTIME)
    def test_unavailable_requested_device_never_falls_back(self):
        payload={'devices':{RUNTIME:[device('iPhone 17','bad',False)],OLD:[device('iPhone 17','old')]}}
        with self.assertRaisesRegex(ValueError,'refusing fallback'):
            select_device(payload,'iPhone',RUNTIME)
    def test_device_family_is_preserved(self):
        payload={'devices':{RUNTIME:[device('iPhone 17','phone'),device('iPad Pro','pad')]}}
        self.assertEqual(select_device(payload,'iPad',RUNTIME)['udid'],'pad')
    def test_selection_is_stable_across_input_order(self):
        choices=[device('iPhone 18','b'),device('iPhone 17','a')]
        self.assertEqual(select_device({'devices':{RUNTIME:choices}},'iPhone',RUNTIME),select_device({'devices':{RUNTIME:list(reversed(choices))}},'iPhone',RUNTIME))
    def test_invalid_identifiers_and_missing_availability_are_not_selected(self):
        choices=[device('iPhone 17',''),dict(name='iPhone 18',udid='not-available'),device('iPad Pro','pad')]
        with self.assertRaises(ValueError):select_device({'devices':{RUNTIME:choices}},'iPhone',RUNTIME)

if __name__=='__main__':unittest.main()
