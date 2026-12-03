"""Permission tests with authentication checks ENABLED (TESTING=False).

These tests prove that:
  - A guest (no session) is redirected to /login on every write route.
  - A viewer is refused with a flash message on every write route.
  - An editor/owner can perform writes.

CSRF is still disabled via WTF_CSRF_ENABLED=False so we can POST without tokens.
"""
from __future__ import annotations

import os

import pytest
from werkzeug.security import generate_password_hash


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def auth_app():
    """Flask app with TESTING=False so login_required and _require_editor run."""
    from app import create_app
    db_url = os.environ.get("DATABASE_URL", "postgresql://localhost/ipl")
    app = create_app(db_url)
    app.config["TESTING"] = False
    app.config["WTF_CSRF_ENABLED"] = False
    return app


@pytest.fixture(scope="module")
def guest_client(auth_app):
    return auth_app.test_client()


@pytest.fixture(scope="module")
def _perm_users(conn, auth_app, board_id):
    """Create a viewer and an editor user; add them to the seeded board.
    Yield (viewer_id, editor_id); clean up afterwards.
    """
    pw_hash = generate_password_hash("ValidPass1")
    viewer_row = conn.execute(
        """INSERT INTO app_user (username, email, display_name, password_hash)
           VALUES ('perm_viewer', 'perm_viewer@example.com', 'Perm Viewer', %s)
           ON CONFLICT (username) DO UPDATE SET password_hash = EXCLUDED.password_hash
           RETURNING user_id""",
        (pw_hash,),
    ).fetchone()
    editor_row = conn.execute(
        """INSERT INTO app_user (username, email, display_name, password_hash)
           VALUES ('perm_editor', 'perm_editor@example.com', 'Perm Editor', %s)
           ON CONFLICT (username) DO UPDATE SET password_hash = EXCLUDED.password_hash
           RETURNING user_id""",
        (pw_hash,),
    ).fetchone()
    viewer_id = viewer_row["user_id"]
    editor_id = editor_row["user_id"]

    conn.execute(
        "INSERT INTO board_member (board_id, user_id, role) VALUES (%s, %s, 'viewer') "
        "ON CONFLICT (board_id, user_id) DO UPDATE SET role = 'viewer'",
        (board_id, viewer_id),
    )
    conn.execute(
        "INSERT INTO board_member (board_id, user_id, role) VALUES (%s, %s, 'editor') "
        "ON CONFLICT (board_id, user_id) DO UPDATE SET role = 'editor'",
        (board_id, editor_id),
    )
    conn.commit()

    yield viewer_id, editor_id

    conn.execute("DELETE FROM board_member WHERE user_id IN (%s, %s)", (viewer_id, editor_id))
    conn.execute("DELETE FROM app_user WHERE user_id IN (%s, %s)", (viewer_id, editor_id))
    conn.commit()


def _logged_in_client(auth_app, username: str, password: str = "ValidPass1"):
    """Return a test client whose session is logged in as the given user."""
    c = auth_app.test_client()
    c.post("/login", data={"identifier": username, "password": password})
    return c


# ---------------------------------------------------------------------------
# Guest is refused on all write routes
# ---------------------------------------------------------------------------

class TestGuestRefused:
    def test_guest_add_pick_redirects_to_login(self, guest_client):
        resp = guest_client.post("/draft/picks", data={
            "player_id": "1", "role_slot": "BAT", "priority": "3",
            "max_bid_cr": "10", "notes": "",
        })
        assert resp.status_code == 302
        assert "/login" in resp.headers["Location"]

    def test_guest_delete_pick_redirects_to_login(self, guest_client):
        resp = guest_client.post("/draft/picks/1/delete")
        assert resp.status_code == 302
        assert "/login" in resp.headers["Location"]

    def test_guest_update_pick_redirects_to_login(self, guest_client):
        resp = guest_client.post("/draft/picks/1", data={
            "role_slot": "BAT", "priority": "3", "max_bid_cr": "10",
            "status": "Target", "notes": "", "version": "1",
        })
        assert resp.status_code == 302
        assert "/login" in resp.headers["Location"]


# ---------------------------------------------------------------------------
# Viewer is refused on all write routes
# ---------------------------------------------------------------------------

class TestViewerRefused:
    def test_viewer_add_pick_refused(self, auth_app, conn, board_id, _perm_users):
        viewer_id, _ = _perm_users
        # Find an Indian player not on the board
        pid = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 1"
        ).fetchone()["player_id"]
        client = _logged_in_client(auth_app, "perm_viewer")
        resp = client.post("/draft/picks", data={
            "player_id": str(pid), "role_slot": "BAT", "priority": "3",
            "max_bid_cr": "10", "notes": "",
        }, follow_redirects=True)
        assert resp.status_code == 200
        assert b"editor" in resp.data.lower() or b"owner" in resp.data.lower()

    def test_viewer_delete_pick_refused(self, auth_app, conn, board_id, _perm_users):
        # Insert a pick directly so we have something to try to delete
        pid = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 1"
        ).fetchone()["player_id"]
        conn.execute(
            "DELETE FROM draft_pick WHERE board_id = %s AND player_id = %s",
            (board_id, pid),
        )
        conn.execute(
            "INSERT INTO draft_pick (board_id, player_id, role_slot, priority, max_bid_cr) "
            "VALUES (%s, %s, 'BAT', 3, 10)",
            (board_id, pid),
        )
        conn.commit()
        pick_id = conn.execute(
            "SELECT pick_id FROM draft_pick WHERE board_id = %s AND player_id = %s",
            (board_id, pid),
        ).fetchone()["pick_id"]

        client = _logged_in_client(auth_app, "perm_viewer")
        resp = client.post(f"/draft/picks/{pick_id}/delete", follow_redirects=True)
        assert resp.status_code == 200
        assert b"editor" in resp.data.lower() or b"owner" in resp.data.lower()

        # Pick must still exist
        still_there = conn.execute(
            "SELECT pick_id FROM draft_pick WHERE pick_id = %s", (pick_id,)
        ).fetchone()
        conn.execute("DELETE FROM draft_pick WHERE pick_id = %s", (pick_id,))
        conn.commit()
        assert still_there is not None

    def test_viewer_update_pick_refused(self, auth_app, conn, board_id, _perm_users):
        pid = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 1"
        ).fetchone()["player_id"]
        conn.execute(
            "DELETE FROM draft_pick WHERE board_id = %s AND player_id = %s",
            (board_id, pid),
        )
        conn.execute(
            "INSERT INTO draft_pick (board_id, player_id, role_slot, priority, max_bid_cr) "
            "VALUES (%s, %s, 'BAT', 3, 10)",
            (board_id, pid),
        )
        conn.commit()
        pick_id = conn.execute(
            "SELECT pick_id FROM draft_pick WHERE board_id = %s AND player_id = %s",
            (board_id, pid),
        ).fetchone()["pick_id"]

        client = _logged_in_client(auth_app, "perm_viewer")
        resp = client.post(f"/draft/picks/{pick_id}", data={
            "role_slot": "BAT", "priority": "3", "max_bid_cr": "12",
            "status": "Target", "notes": "", "version": "1",
        }, follow_redirects=True)
        assert resp.status_code == 200
        assert b"editor" in resp.data.lower() or b"owner" in resp.data.lower()

        conn.execute("DELETE FROM draft_pick WHERE pick_id = %s", (pick_id,))
        conn.commit()


# ---------------------------------------------------------------------------
# Editor can perform writes
# ---------------------------------------------------------------------------

class TestEditorAllowed:
    def test_editor_can_add_pick(self, auth_app, conn, board_id, _perm_users):
        _, editor_id = _perm_users
        pid = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 1"
        ).fetchone()["player_id"]
        conn.execute(
            "DELETE FROM draft_pick WHERE board_id = %s AND player_id = %s",
            (board_id, pid),
        )
        conn.commit()

        client = _logged_in_client(auth_app, "perm_editor")
        resp = client.post("/draft/picks", data={
            "player_id": str(pid), "role_slot": "BAT", "priority": "3",
            "max_bid_cr": "10", "notes": "editor test",
        }, follow_redirects=True)
        # Should succeed (no "need editor" message)
        assert resp.status_code == 200
        assert b"editor or owner" not in resp.data.lower()

        conn.execute("DELETE FROM draft_pick WHERE board_id = %s AND player_id = %s",
                     (board_id, pid))
        conn.commit()
