Discord bot that logs server info and server-hopping events
to a Firebase Realtime Database via the firebase-admin SDK.
"""

import os
import asyncio
import logging
import discord
from discord.ext import commands
from firebase_admin_client import init_app as init_firebase_app, FirebaseDB
from cogs.watcher import AlertWatcher
from cogs.log_watcher import LogWatcher

# --------------------------------------------------------------------------- #
# Logging
# --------------------------------------------------------------------------- #
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
log = logging.getLogger("discord-bot")

# --------------------------------------------------------------------------- #
# Config
# --------------------------------------------------------------------------- #
DISCORD_TOKEN = os.environ.get("DISCORD_BOT_TOKEN")
if not DISCORD_TOKEN:
    raise RuntimeError("DISCORD_BOT_TOKEN secret is not set.")

# --------------------------------------------------------------------------- #
# Firebase — initialise the Admin SDK once, then create the write wrapper
# --------------------------------------------------------------------------- #
init_firebase_app()          # reads FIREBASE_DATABASE_URL + service account
db = FirebaseDB()            # drop-in replacement for old FirebaseClient

# --------------------------------------------------------------------------- #
# Bot setup
# --------------------------------------------------------------------------- #
intents = discord.Intents.default()
intents.guilds = True
intents.message_content = True  # required for prefix commands (!, !serverinfo, etc.)
intents.members = False  # not needed; member count comes from guild.member_count

bot = commands.Bot(command_prefix="!", intents=intents)


# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
def guild_payload(guild: discord.Guild) -> dict:
    """Return a dict of basic server info for a guild."""
    return {
        "id": str(guild.id),
        "name": guild.name,
        "member_count": guild.member_count,
        "owner_id": str(guild.owner_id) if guild.owner_id else None,
        "created_at": guild.created_at.isoformat(),
        "icon_url": str(guild.icon.url) if guild.icon else None,
    }


def log_event(event_type: str, guild: discord.Guild) -> None:
    """Write a server-hopping event to Firebase /events/<guild_id>/."""
    from datetime import datetime, timezone
    timestamp = datetime.now(timezone.utc).isoformat()
    path = f"events/{guild.id}/{event_type.lower()}"
    db.put(path, {"type": event_type, "guild_id": str(guild.id), "guild_name": guild.name, "timestamp": timestamp})
    log.info("Logged event %s for guild %s (%s)", event_type, guild.name, guild.id)


def upsert_server(guild: discord.Guild) -> None:
    """Write/update server info to Firebase /servers/<guild_id>/."""
    db.put(f"servers/{guild.id}", guild_payload(guild))
    log.info("Upserted server %s (%s) in Firebase", guild.name, guild.id)


# --------------------------------------------------------------------------- #
# Events
# --------------------------------------------------------------------------- #
@bot.event
async def on_ready():
    log.info("Logged in as %s (id=%s)", bot.user, bot.user.id)
    log.info("Connected to %d server(s). Syncing to Firebase...", len(bot.guilds))

    # Load cogs (pass db after it is confirmed ready)
    if not bot.cogs.get("AlertWatcher"):
        await bot.add_cog(AlertWatcher(bot, db))
    if not bot.cogs.get("LogWatcher"):
        await bot.add_cog(LogWatcher(bot, db))

    # Sync all current guilds on startup
    loop = asyncio.get_event_loop()
    for guild in bot.guilds:
        await loop.run_in_executor(None, upsert_server, guild)

    log.info("Startup sync complete.")


@bot.event
async def on_guild_join(guild: discord.Guild):
    """Fires when the bot joins a new server."""
    log.info("Joined guild: %s (%s)", guild.name, guild.id)
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, upsert_server, guild)
    await loop.run_in_executor(None, log_event, "join", guild)


@bot.event
async def on_guild_remove(guild: discord.Guild):
    """Fires when the bot leaves / is removed from a server."""
    log.info("Left guild: %s (%s)", guild.name, guild.id)
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, log_event, "leave", guild)
    # Mark the server as left in Firebase (keep historical data)
    from datetime import datetime, timezone
    db.patch(
        f"servers/{guild.id}",
        {"left_at": datetime.now(timezone.utc).isoformat(), "currently_member": False},
    )


@bot.event
async def on_guild_update(before: discord.Guild, after: discord.Guild):
    """Fires when a server's name/icon/etc. changes."""
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, upsert_server, after)


# --------------------------------------------------------------------------- #
# Embed factory
# --------------------------------------------------------------------------- #
EMBED_COLOR = discord.Color.from_rgb(219, 68, 85)   # pink/red side strip
FOOTER_TEXT = "Cherry Finder | https://discord.gg/Cherryfinder"


def make_embed(
    title: str,
    description: str | None = None,
    thumbnail_url: str | None = None,
) -> discord.Embed:
    """Return a branded embed with the shared color strip and footer."""
    embed = discord.Embed(
        title=title,
        description=description,
        color=EMBED_COLOR,
    )
    if thumbnail_url:
        embed.set_thumbnail(url=thumbnail_url)
    embed.set_footer(text=FOOTER_TEXT)
    return embed


# --------------------------------------------------------------------------- #
# Reaction helper
# --------------------------------------------------------------------------- #
# Predefined emoji sets — one per embed category.
R_ALERT       = ("🔔", "💀", "👀")   # automated alert / watcher post
R_ITEM_ADD    = ("💰", "✅", "👍")   # !additem success
R_ITEM_LIST   = ("📦", "👀")         # !items list
R_ITEM_REMOVE = ("🗑️", "✅")        # !removeitem success
R_SERVER      = ("🏠", "✅")         # !serverinfo
R_SERVERS     = ("🌐", "✅")         # !servers list
R_SYNC        = ("🔄", "✅")         # !syncall complete
R_CHANNEL_SET = ("📢", "✅")         # !setchannel
R_TEST_ALERT  = ("🔔", "⏳")         # !testalert queued
R_ERROR       = ("❌",)              # any error / warning embed


async def react(msg: discord.Message, *emojis: str) -> None:
    """Add emoji reactions to *msg* in order, silently ignoring permission errors."""
    for emoji in emojis:
        try:
            await msg.add_reaction(emoji)
        except (discord.HTTPException, discord.Forbidden):
            pass


# --------------------------------------------------------------------------- #
# Commands
# --------------------------------------------------------------------------- #
@bot.command(name="serverinfo", help="Fetch info about this server and log it to Firebase.")
async def serverinfo(ctx: commands.Context):
    guild = ctx.guild
    if guild is None:
        msg = await ctx.send(embed=make_embed(
            title="⚠️ Not in a server",
            description="This command must be run inside a server.",
        ))
        await react(msg, *R_ERROR)
        return

    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, upsert_server, guild)

    embed = make_embed(
        title=f"Server Info — {guild.name}",
        thumbnail_url=str(guild.icon.url) if guild.icon else None,
    )
    embed.add_field(name="Server ID",    value=f"`{guild.id}`",                        inline=True)
    embed.add_field(name="Members",      value=f"{guild.member_count:,}",               inline=True)
    embed.add_field(name="Owner ID",     value=f"`{guild.owner_id}`",                   inline=True)
    embed.add_field(name="Created",      value=guild.created_at.strftime("%Y-%m-%d"),   inline=True)
    embed.add_field(name="Firebase",     value="Synced ✓",                              inline=True)

    msg = await ctx.send(embed=embed)
    await react(msg, *R_SERVER)


@bot.command(name="servers", help="List all servers this bot is currently in.")
async def servers(ctx: commands.Context):
    if not bot.guilds:
        msg = await ctx.send(embed=make_embed(
            title="Connected Servers (0)",
            description="Not in any servers yet.",
        ))
        await react(msg, *R_ERROR)
        return

    lines = [
        f"**{i}. {g.name}**\nID: `{g.id}` · Members: {g.member_count:,}"
        for i, g in enumerate(bot.guilds, start=1)
    ]
    msg = await ctx.send(embed=make_embed(
        title=f"Connected Servers ({len(bot.guilds)})",
        description="\n\n".join(lines),
        thumbnail_url=str(bot.guilds[0].icon.url) if bot.guilds[0].icon else None,
    ))
    await react(msg, *R_SERVERS)


@bot.command(name="syncall", help="Re-sync all current servers to Firebase.")
@commands.is_owner()
async def syncall(ctx: commands.Context):
    msg = await ctx.send(embed=make_embed(
        title="🔄 Syncing to Firebase…",
        description=f"Syncing **{len(bot.guilds)}** server(s).",
    ))

    loop = asyncio.get_event_loop()
    for guild in bot.guilds:
        await loop.run_in_executor(None, upsert_server, guild)

    await msg.edit(embed=make_embed(
        title="✅ Sync Complete",
        description=f"**{len(bot.guilds)}** server(s) synced to Firebase.",
    ))
    await react(msg, *R_SYNC)


# --------------------------------------------------------------------------- #
# Alert channel config commands
# --------------------------------------------------------------------------- #
@bot.command(name="setchannel", help="Set the channel where automated alerts are posted.")
@commands.has_permissions(manage_channels=True)
async def setchannel(ctx: commands.Context, channel: discord.TextChannel | None = None):
    target = channel or ctx.channel
    guild_id = ctx.guild.id if ctx.guild else "dm"
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(
        None, db.patch, f"config/{guild_id}",
        {"alert_channel_id": str(target.id), "set_by": str(ctx.author.id)},
    )
    msg = await ctx.send(embed=make_embed(
        title="✅ Alert Channel Set",
        description=f"Automated alerts will be posted in {target.mention}.",
    ))
    await react(msg, *R_CHANNEL_SET)


@bot.command(name="testalert", help="Push a test alert through the Firebase watcher pipeline.")
async def testalert(ctx: commands.Context):
    from datetime import datetime, timezone
    guild_id = ctx.guild.id if ctx.guild else "dm"
    key = f"test-{int(datetime.now(timezone.utc).timestamp())}"
    payload = {
        "title":     "🧪 Test Alert — Cherry Finder",
        "value":     "$999.99M/s",
        "stats":     "5 traits",
        "source":    "!testalert command",
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, db.put, f"alerts/{guild_id}/pending/{key}", payload)
    msg = await ctx.send(embed=make_embed(
        title="📬 Test Alert Queued",
        description=(
            "A test entry has been written to Firebase.\n"
            "The watcher will pick it up within **30 seconds** and post it here.\n\n"
            "Use `!setchannel` first if alerts aren't appearing."
        ),
    ))
    await react(msg, *R_TEST_ALERT)


# --------------------------------------------------------------------------- #
# Item tracker helpers
# --------------------------------------------------------------------------- #
def item_key(name: str) -> str:
    """Turn an item name into a safe Firebase key (lowercase, hyphens)."""
    import re
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")


def parse_item_input(raw: str) -> dict | None:
    """
    Parse a pipe-separated item string into a dict.

    Format:  Name | Value | [Stats] | [Thumbnail URL]
    Example: Gold Cerberus | $568.75M/s | 1 traits | https://example.com/img.png

    Returns None if required fields are missing.
    """
    parts = [p.strip() for p in raw.split("|")]
    if len(parts) < 2 or not parts[0] or not parts[1]:
        return None
    return {
        "name":          parts[0],
        "value":         parts[1],
        "stats":         parts[2] if len(parts) > 2 else None,
        "thumbnail_url": parts[3] if len(parts) > 3 else None,
    }


USAGE_ADDITEM = (
    "**Usage:** `!additem Name | Value | [Stats] | [Thumbnail URL]`\n"
    "**Example:** `!additem Gold Cerberus | $568.75M/s | 1 traits | https://example.com/img.png`"
)


# --------------------------------------------------------------------------- #
# Item tracker commands
# --------------------------------------------------------------------------- #
@bot.command(name="additem", aliases=["track"], help="Track an item and log it to Firebase.")
async def additem(ctx: commands.Context, *, raw: str = ""):
    item = parse_item_input(raw)
    if not item:
        msg = await ctx.send(embed=make_embed(title="⚠️ Invalid Input", description=USAGE_ADDITEM))
        await react(msg, *R_ERROR)
        return

    guild_id = ctx.guild.id if ctx.guild else "dm"
    key = item_key(item["name"])
    from datetime import datetime, timezone
    payload = {**item, "added_by": str(ctx.author.id), "timestamp": datetime.now(timezone.utc).isoformat()}
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, db.put, f"items/{guild_id}/{key}", payload)

    embed = make_embed(title=item["name"], thumbnail_url=item["thumbnail_url"])
    embed.add_field(name="💰 Value",    value=item["value"],        inline=True)
    if item["stats"]:
        embed.add_field(name="📊 Stats", value=item["stats"],       inline=True)
    embed.add_field(name="👤 Added by", value=ctx.author.mention,  inline=True)
    embed.add_field(name="Firebase",    value="Logged ✓",          inline=True)

    msg = await ctx.send(embed=embed)
    await react(msg, *R_ITEM_ADD)


@bot.command(name="items", help="List all tracked items for this server.")
async def items(ctx: commands.Context):
    guild_id = ctx.guild.id if ctx.guild else "dm"
    loop = asyncio.get_event_loop()
    data = await loop.run_in_executor(None, db.get, f"items/{guild_id}")

    if not data:
        msg = await ctx.send(embed=make_embed(
            title="📦 Tracked Items",
            description="No items tracked yet. Use `!additem` to add one.",
        ))
        await react(msg, *R_ITEM_LIST)
        return

    lines = []
    for i, (_, item) in enumerate(data.items(), start=1):
        line = f"**{i}. {item['name']}** — {item['value']}"
        if item.get("stats"):
            line += f" · {item['stats']}"
        lines.append(line)

    msg = await ctx.send(embed=make_embed(
        title=f"📦 Tracked Items ({len(data)})",
        description="\n".join(lines),
    ))
    await react(msg, *R_ITEM_LIST)


@bot.command(name="removeitem", aliases=["untrack"], help="Remove a tracked item by name.")
async def removeitem(ctx: commands.Context, *, name: str = ""):
    if not name:
        msg = await ctx.send(embed=make_embed(
            title="⚠️ Missing Name",
            description="**Usage:** `!removeitem Item Name`",
        ))
        await react(msg, *R_ERROR)
        return

    guild_id = ctx.guild.id if ctx.guild else "dm"
    key = item_key(name)
    loop = asyncio.get_event_loop()

    existing = await loop.run_in_executor(None, db.get, f"items/{guild_id}/{key}")
    if not existing:
        msg = await ctx.send(embed=make_embed(
            title="❌ Not Found",
            description=f"No item named **{name}** is being tracked.",
        ))
        await react(msg, *R_ERROR)
        return

    await loop.run_in_executor(None, db.delete, f"items/{guild_id}/{key}")

    msg = await ctx.send(embed=make_embed(
        title="🗑️ Item Removed",
        description=f"**{existing['name']}** has been removed from tracking.",
    ))
    await react(msg, *R_ITEM_REMOVE)


# --------------------------------------------------------------------------- #
# Entry point
# --------------------------------------------------------------------------- #
if __name__ == "__main__":
    bot.run(DISCORD_TOKEN)
