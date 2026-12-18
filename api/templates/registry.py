from .catalog import CATALOG

if "." in __package__:
    from ..schemas import OutputFormat, TemplateBlueprint
else:
    from schemas import OutputFormat, TemplateBlueprint


def list_templates(output_format: OutputFormat | None = None) -> list[TemplateBlueprint]:
    return [t.model_copy(deep=True) for t in CATALOG if output_format is None or t.format == output_format]


def get_template(template_id: str) -> TemplateBlueprint | None:
    return next((t.model_copy(deep=True) for t in CATALOG if t.template_id == template_id), None)
