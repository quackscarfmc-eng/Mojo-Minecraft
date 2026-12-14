#!/usr/bin/env python3
"""Validate the Minecraft (Java Edition) player-physics model that will be
ported 1:1 into src/player.mojo.

The game runs physics in fixed 50 ms ticks (20 TPS) exactly like Minecraft,
so all constants are per-tick quantities in blocks/tick.

Model per tick (ground/air, derived from the decompiled LivingEntity.travel
tick order: accelerate -> move -> gravity -> drag):

  v.x/z += accel * input_dir        (moveFlying / moveRelative)
  move by (0.98*v.x, v.y, 0.98*v.z) (Entity.move applies the 0.98 horizontal
                                     factor; vertical moves at full v.y)
  v.y = (v.y - 0.08) * 0.98         (gravity then vertical drag)
  v.x/z *= drag                     (0.6*0.91=0.546 on ground, 0.91 in air)

Published reference values (Minecraft Wiki, Transportation / Player pages):
  walk 4.317 m/s, sprint 5.612 m/s, sneak 1.295 m/s, sprint-jump 7.127 m/s,
  jump apex 1.2522 blocks, jump airtime ~12 ticks (0.6 s).
"""

TICKS_PER_SEC = 20.0

# ---- constants (per tick) ----
WALK_SPEED = 0.1          # movement-speed attribute
SPRINT_MULT = 1.3         # sprint attribute modifier (+30%)
SNEAK_INPUT = 0.3         # sneaking input multiplier
AIR_ACCEL = 0.02          # jumpMovementFactor
AIR_ACCEL_SPRINT = 0.026
GRAVITY = 0.08
V_DRAG = 0.98
GROUND_SLIP = 0.6
FRICTION = 0.91
MOVE_SCALE = 0.98         # horizontal move scaling inside Entity.move
JUMP_VEL = 0.42
SPRINT_JUMP_BOOST = 0.2


def sim(sprint=False, sneak=False, jump=False, ticks=400, dt_jumped=1):
    vx = vy = 0.0
    x = y = 0.0
    on_ground = True
    apex = 0.0
    airtime = 0
    jumped_at = None
    for t in range(ticks):
        # input (forward = 1), sneak scales input like MovementInputFromOptions
        fwd = 1.0
        if sneak:
            fwd *= SNEAK_INPUT
        # acceleration
        if on_ground:
            accel = WALK_SPEED * (SPRINT_MULT if sprint else 1.0)
        else:
            accel = AIR_ACCEL_SPRINT if sprint else AIR_ACCEL
        vx += accel * fwd
        # jump
        if jump and on_ground:
            vy = JUMP_VEL
            if sprint:
                vx += SPRINT_JUMP_BOOST
            on_ground = False
            if jumped_at is None:
                jumped_at = t
        # move
        x += MOVE_SCALE * vx
        y += vy
        if not on_ground:
            airtime += 1
        # gravity + drag
        vy = (vy - GRAVITY) * V_DRAG
        drag = GROUND_SLIP * FRICTION if on_ground else FRICTION
        vx *= drag
        # land on flat ground at y=0
        if not on_ground and y <= 0.0 and vy < 0.0:
            y = 0.0
            vy = 0.0
            on_ground = True
        apex = max(apex, y)
    return x, apex, airtime, jumped_at


def steady(label, **kw):
    x, apex, airtime, _ = sim(ticks=800, **kw)
    # steady-state speed: last 400 ticks
    x2, _, _, _ = sim(ticks=800, **kw)
    x_a, _, _, _ = sim(ticks=400, **kw)
    speed = (x2 - x_a) / 400.0 * TICKS_PER_SEC
    print(f"{label:28s} {speed:7.3f} blocks/s  (apex {apex:.4f})")
    return speed


def jump_cycle():
    """Sustained sprint-jump speed: run sprint-jump cycles, measure average."""
    vx = vy = 0.0
    x = y = 0.0
    on_ground = True
    n = 2000
    for t in range(n):
        if on_ground:
            accel = WALK_SPEED * SPRINT_MULT
        else:
            accel = AIR_ACCEL_SPRINT
        vx += accel * 1.0
        if on_ground:
            vy = JUMP_VEL
            vx += SPRINT_JUMP_BOOST
            on_ground = False
        x += MOVE_SCALE * vx
        y += vy
        vy = (vy - GRAVITY) * V_DRAG
        vx *= (GROUND_SLIP * FRICTION if on_ground else FRICTION)
        if not on_ground and y <= 0.0 and vy < 0.0:
            y = 0.0
            vy = 0.0
            on_ground = True
    print(f"{'sprint-jump (cycle avg)':28s} {x / n * TICKS_PER_SEC:7.3f} blocks/s")


print("=== reference targets: walk 4.317 | sprint 5.612 | sneak 1.295 ===")
steady("walk", sprint=False, sneak=False, jump=False)
steady("sprint", sprint=True, sneak=False, jump=False)
steady("sneak", sprint=False, sneak=True, jump=False)
print("=== jump: apex target 1.2522, airtime ~12 ticks ===")
x, apex, airtime, _ = sim(sprint=False, jump=True, ticks=40)
print(f"jump apex {apex:.4f} blocks, airtime {airtime} ticks")
jump_cycle()
