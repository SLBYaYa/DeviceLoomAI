def register_extensions(mcp, leases, queues, run):
    import farm
    import cloud_devices
    import workflows
    import releases
    import team_projects
    import project_tools
    import swiftui_reload
    from devices import canonical_device, device_kind
    from fold_device import fold
    from typing import Literal

    @mcp.tool()
    async def set_fold_posture(device: str, pose: Literal["closed", "half-open", "open"]) -> dict:
        """Set and confirm the posture of a claimed iPhone Duo simulator or foldable Android emulator."""
        canonical = canonical_device(device)
        if device_kind(canonical) not in {"simulator", "android"}:
            raise ValueError("Select a claimed iPhone Duo simulator or foldable Android emulator")
        async with queues[canonical]:
            return await fold(leases.require(canonical), pose)

    close_swiftui = swiftui_reload.register(mcp, leases, queues, run)
    close_previews = project_tools.register(mcp, leases, queues, run)
    close_farm = farm.register(mcp, leases, queues, run)
    workflows.register(mcp, leases, queues, run)
    team_projects.register(mcp, leases, queues, run)
    releases.register(mcp, leases, queues, run)
    close_cloud = cloud_devices.register(mcp, leases, queues, run)


    async def cleanup():
        import asyncio
        await asyncio.gather(close_farm(), close_cloud(), close_previews(), close_swiftui())

    return cleanup
