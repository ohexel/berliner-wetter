import bz2
import hashlib
import logging
from dataclasses import replace

import pytest

from src import download_icon_d2_grid
from src.icon_grid_contract import (
    ICON_D2_GRID_CONTRACT,
)


def test_icon_d2_grid_contract_cardinalities() -> None:
    assert ICON_D2_GRID_CONTRACT.vertex_count == 272_089
    assert ICON_D2_GRID_CONTRACT.cell_count == 542_040
    assert ICON_D2_GRID_CONTRACT.vertices_per_cell == 3
    assert (
        ICON_D2_GRID_CONTRACT.topology_row_count
        == 1_626_120
    )
    assert (
        ICON_D2_GRID_CONTRACT.field_point_count
        == ICON_D2_GRID_CONTRACT.cell_count
    )


def test_icon_d2_grid_contract_uses_canonical_raw_path() -> None:
    assert str(ICON_D2_GRID_CONTRACT.source_path) == (
        "data/raw/icon_d2_grid/"
        "icon_grid_0047_R19B07_L.nc.bz2"
    )


class _FakeResponse:
    status_code = 200
    url = "http://example.invalid/grid.nc"
    headers: dict = {}
    history: list = []

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def raise_for_status(self):
        pass

    def iter_content(self, chunk_size):
        yield b"grid bytes"


class _FakeSession:
    def get(self, *args, **kwargs):
        return _FakeResponse()


def test_grid_download_stores_verified_file_compressed(tmp_path, monkeypatch) -> None:
    contract = replace(
        ICON_D2_GRID_CONTRACT,
        source_url_sha256=hashlib.sha256(b"grid bytes").hexdigest(),
    )
    monkeypatch.setattr(download_icon_d2_grid, "ICON_D2_GRID_CONTRACT", contract)
    target = tmp_path / "grid.nc.bz2"

    download_icon_d2_grid.download_file(_FakeSession(), target, logging.getLogger())

    assert bz2.decompress(target.read_bytes()) == b"grid bytes"
    assert list(tmp_path.iterdir()) == [target]


def test_grid_download_rejects_unexpected_bytes(tmp_path) -> None:
    target = tmp_path / "grid.nc.bz2"
    target.write_bytes(b"previous grid")

    with pytest.raises(ValueError, match="SHA-256"):
        download_icon_d2_grid.download_file(
            _FakeSession(), target, logging.getLogger()
        )

    assert target.read_bytes() == b"previous grid"
    assert list(tmp_path.iterdir()) == [target]
