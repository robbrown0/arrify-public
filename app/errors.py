"""Errors shared by HTTP, catalog and media services."""

class HTTPError(Exception):
    """Keep handler errors identical for imported and module-launched servers."""
    def __init__(self, status, message):
        self.status, self.message = status, message

class CatalogError(Exception):
    """A catalog item is unavailable or failed validation."""
