"""Runs every scenario in tests/features/*.feature (SWM-231)."""
from pytest_bdd import scenarios

scenarios(".")
