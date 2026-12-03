"""IPL Analytics - Flask application factory."""
import os

from flask import Flask, render_template, session
from flask_wtf.csrf import CSRFProtect

from . import db
from .config import database_conninfo, flask_secret_key

csrf = CSRFProtect()


def create_app(conninfo: str | None = None) -> Flask:
    app = Flask(__name__)
    app.config["SECRET_KEY"] = flask_secret_key()
    db.init_pool(conninfo or database_conninfo())
    csrf.init_app(app)

    # Production hardening: when running on App Engine (GAE_ENV is set by the runtime)
    # lock down cookies and disable the debug page so tracebacks never reach the user.
    if os.environ.get("GAE_ENV"):
        app.config["SESSION_COOKIE_SECURE"]   = True
        app.config["SESSION_COOKIE_HTTPONLY"] = True
        app.config["SESSION_COOKIE_SAMESITE"] = "Lax"
        app.config["DEBUG"] = False

        @app.errorhandler(500)
        def internal_error(exc):
            return render_template("errors/500.html"), 500

    from .routes import bp as core_bp
    app.register_blueprint(core_bp)

    from .draft import bp as draft_bp
    app.register_blueprint(draft_bp)

    from .report import bp as report_bp
    app.register_blueprint(report_bp)

    from .auth import bp as auth_bp
    app.register_blueprint(auth_bp)

    from .players import bp as players_bp
    app.register_blueprint(players_bp)

    @app.context_processor
    def nav_helpers():
        return {"has_endpoint": lambda name: name in app.view_functions}

    @app.context_processor
    def inject_current_user():
        """Expose current_user dict to all templates."""
        user_id = session.get("user_id")
        if user_id:
            from .db import query_one
            row = query_one(
                "SELECT user_id, display_name FROM app_user WHERE user_id = %s",
                (user_id,),
            )
            if row:
                return {"current_user": dict(row), "is_guest": False}
        if session.get("is_guest"):
            return {"current_user": None, "is_guest": True}
        return {"current_user": None, "is_guest": False}

    return app
