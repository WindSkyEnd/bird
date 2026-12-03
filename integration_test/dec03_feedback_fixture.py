"""Serve a fresh, loopback-only fixture for dec03_feedback_backend_test.dart.

Run with PYTHONPATH pointing to continuous/src/{api,storage,network} and
continuous/tests/continuous_v2 in the BirdBox backend checkout.
"""

from contextlib import asynccontextmanager
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory

import uvicorn
from birdbox_backend.database import connect
from birdbox_backend.main import create_app
from test_atomic_http import install_storage_protocol
from test_continuous_follow import Fixture
from test_dec03_feedback import add_import, seed_recognition


def serve(root: Path):
    fixture = Fixture(root, count=2)
    try:
        seed_recognition(fixture)
        add_import(fixture)
        install_storage_protocol(fixture.storage)
        app = create_app(fixture.settings)
        backend_lifespan = app.router.lifespan_context

        @asynccontextmanager
        async def lifespan(instance):
            async with backend_lifespan(instance):
                # Startup correctly fails abandoned jobs. Start this fixture's
                # analysis after recovery so the app can exercise cancellation.
                now = datetime.now(UTC).isoformat()
                with connect(fixture.settings) as db:
                    db.execute("UPDATE jobs SET created_at=?, updated_at=?", (now, now))
                    db.execute("UPDATE jobs SET job_state='running', workflow_stage='analyzing', finished_at=NULL, "
                               "available_actions_json='[\"cancel\"]' WHERE id='j'")
                    db.commit()
                yield

        app.router.lifespan_context = lifespan
        app.state.copy_rc3.storage = fixture.storage
        storage_call = fixture.storage.call

        def call(method, params, timeout=None):
            if getattr(app.state, "fail_device_read", False) and method == "devices.list":
                raise OSError("fixture storage connection lost")
            response = storage_call(method, params, timeout)
            if method == "devices.list":
                for device in response["devices"]:
                    device.update(
                        kind="memory_card" if device["can_be_source"] else "usb_flash",
                        kind_confidence="high",
                        identity_confidence="strong",
                        target_block_reasons=[],
                    )
            return response

        fixture.storage.call = call

        @app.get("/fixture/dec03")
        def fixture_identity():
            return {"data": {"fixture": "dec03-feedback"}}

        @app.post("/fixture/storage-failure/{enabled}")
        def storage_failure(enabled: bool):
            app.state.fail_device_read = enabled
            return {"data": {"enabled": enabled}}

        @app.post("/fixture/block-copy/{enabled}")
        def block_copy(enabled: bool):
            fixture.storage.block = enabled
            if enabled:
                fixture.storage.release.clear()
            else:
                fixture.storage.release.set()
            return {"data": {"enabled": enabled}}

        uvicorn.run(app, host="127.0.0.1", port=8771)
    finally:
        fixture.close()


if __name__ == "__main__":
    with TemporaryDirectory(prefix="birdbox-feedback-ui-") as root:
        serve(Path(root))
