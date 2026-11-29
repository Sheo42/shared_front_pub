"""The site checks of sites.py (README.md, section 3)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sites  # noqa: E402

NET = "SUBNET=172.31.252.0/29\nGATEWAY=172.31.252.1\nCADDY_IP=172.31.252.2\nDYNAMIC_RANGE=172.31.252.4/30\n"
OTHER = "SUBNET=172.31.250.0/29\nGATEWAY=172.31.250.1\nCADDY_IP=172.31.250.2\nDYNAMIC_RANGE=172.31.250.4/30\n"


def site(folder: Path, name: str, net: str = NET, caddy: str = "a.example.org {\n\trespond ok\n}\n") -> None:
    (folder / f"{name}.net").write_text(net)
    (folder / f"{name}.caddy").write_text(caddy)


def test_two_sites_give_one_network_each_with_caddy_at_its_address(tmp_path: Path) -> None:
    site(tmp_path, "app")
    site(tmp_path, "web", OTHER)
    found = sites.read_sites(tmp_path)
    assert [s.name for s in found] == ["app", "web"]
    out = sites.compose(found, "edge")
    assert out["services"]["caddy"]["networks"] == {
        "edge-web": {"ipv4_address": "172.31.250.2"},
        "edge-app": {"ipv4_address": "172.31.252.2"},
    }
    assert out["networks"]["edge-app"] == {"external": True, "name": "edge-app"}


def test_the_networks_lines_and_the_compose_output(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    site(tmp_path, "app")
    assert sites.main(["networks", str(tmp_path), "edge"]) == 0
    assert capsys.readouterr().out == "edge-app 172.31.252.0/29 172.31.252.1 172.31.252.4/30\n"
    assert sites.main(["compose", str(tmp_path), "edge"]) == 0
    assert "edge-app" in json.loads(capsys.readouterr().out)["networks"]


def test_an_empty_folder_is_no_site(tmp_path: Path) -> None:
    assert sites.read_sites(tmp_path) == []


@pytest.mark.parametrize(
    "name",
    ["notes.txt", "Bad.caddy", "1site.net", "a_b.caddy", ".hidden.caddy", "site.caddy.bak", "public.env"],
)
def test_any_other_file_is_refused(tmp_path: Path, name: str) -> None:
    """The folder is mounted into Caddy whole: nothing but site files may be in it."""
    site(tmp_path, "app")
    (tmp_path / name).write_text("x")
    with pytest.raises(sites.SiteError, match="only <site>.caddy and <site>.net"):
        sites.read_sites(tmp_path)


def test_a_folder_or_a_link_is_refused(tmp_path: Path) -> None:
    site(tmp_path, "app")
    (tmp_path / "other.caddy").symlink_to(tmp_path / "app.caddy")
    with pytest.raises(sites.SiteError):
        sites.read_sites(tmp_path)


@pytest.mark.parametrize("missing", ["net", "caddy"])
def test_a_site_is_both_files(tmp_path: Path, missing: str) -> None:
    site(tmp_path, "app")
    (tmp_path / f"app.{missing}").unlink()
    with pytest.raises(sites.SiteError, match="a site is both files"):
        sites.read_sites(tmp_path)


def test_two_sites_on_overlapping_subnets_are_refused(tmp_path: Path) -> None:
    site(tmp_path, "a")
    site(tmp_path, "b", NET.replace("172.31.252.0/29", "172.31.252.0/28").replace("252.4/30", "252.12/30"))
    with pytest.raises(sites.SiteError, match="overlap"):
        sites.read_sites(tmp_path)


@pytest.mark.parametrize(
    ("change", "said"),
    [
        (("SUBNET=172.31.252.0/29", "SUBNET=8.8.8.0/29"), "not a private range"),
        (("SUBNET=172.31.252.0/29", "SUBNET=172.31.252.0/30"), "smaller than a /29"),
        (("SUBNET=172.31.252.0/29", "SUBNET=172.31.252.1/29"), "host bits"),
        (("GATEWAY=172.31.252.1", "GATEWAY=172.31.253.1"), "GATEWAY 172.31.253.1 is not a host address"),
        (("CADDY_IP=172.31.252.2", "CADDY_IP=172.31.252.7"), "CADDY_IP 172.31.252.7 is not a host address"),
        (("CADDY_IP=172.31.252.2", "CADDY_IP=172.31.252.1"), "must not be the GATEWAY"),
        (("CADDY_IP=172.31.252.2", "CADDY_IP=172.31.252.5"), "holds CADDY_IP"),
        (("DYNAMIC_RANGE=172.31.252.4/30", "DYNAMIC_RANGE=172.31.253.4/30"), "not inside SUBNET"),
        (("DYNAMIC_RANGE=172.31.252.4/30", "DYNAMIC_RANGE=172.31.252.0/30"), "holds GATEWAY"),
        (("CADDY_IP=172.31.252.2\n", ""), "CADDY_IP missing"),
        (("GATEWAY=172.31.252.1", "GATEWAY=172.31.252.1\nGATEWAY=172.31.252.1"), "given twice"),
        (("GATEWAY=172.31.252.1", "GATEWAY=172.31.252.1 # comment"), "expected one of"),
        (("GATEWAY=172.31.252.1", "GATEWAY=172.31.252.1\nIMAGE=evil"), "expected one of"),
    ],
)
def test_a_bad_net_file_is_refused_with_its_reason(tmp_path: Path, change: tuple[str, str], said: str) -> None:
    site(tmp_path, "app", NET.replace(*change))
    with pytest.raises(sites.SiteError, match=said):
        sites.read_sites(tmp_path)


def test_comments_and_blank_lines_are_allowed(tmp_path: Path) -> None:
    site(tmp_path, "app", "# the app network\n\n" + NET)
    assert sites.read_sites(tmp_path)[0].caddy_ip.exploded == "172.31.252.2"


@pytest.mark.parametrize("project", ["Edge", "-edge", "edge prod", ""])
def test_a_bad_project_name_is_refused(tmp_path: Path, project: str) -> None:
    assert sites.main(["networks", str(tmp_path), project]) == 1


def test_no_folder_is_refused(tmp_path: Path) -> None:
    assert sites.main(["networks", str(tmp_path / "none"), "edge"]) == 1
