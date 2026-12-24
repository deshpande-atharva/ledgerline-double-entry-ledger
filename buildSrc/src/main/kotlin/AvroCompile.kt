import org.apache.avro.Schema
import org.apache.avro.compiler.specific.SpecificCompiler
import org.apache.avro.generic.GenericData
import org.gradle.api.DefaultTask
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.provider.ListProperty
import org.gradle.api.tasks.CacheableTask
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.InputDirectory
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction

/**
 * Generates Java classes from Avro schema files. Schemas named in [parseFirst] are parsed before
 * the others, in that order, so later schemas can refer to the types they define.
 */
@CacheableTask
abstract class AvroCompile : DefaultTask() {

    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val schemaDir: DirectoryProperty

    @get:Input
    abstract val parseFirst: ListProperty<String>

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @TaskAction
    fun compile() {
        val out = outputDir.get().asFile
        out.deleteRecursively()
        out.mkdirs()
        val files = schemaDir.get().asFile.listFiles { f -> f.name.endsWith(".avsc") }!!
            .sortedBy { it.name }
        val first = parseFirst.get()
        val ordered = first.map { name -> files.first { it.name == name } } +
            files.filter { it.name !in first }
        val parser = Schema.Parser()
        for (file in ordered) {
            val schema = parser.parse(file)
            val compiler = SpecificCompiler(schema)
            compiler.setStringType(GenericData.StringType.String)
            compiler.setOutputCharacterEncoding("UTF-8")
            compiler.compileToDestination(file, out)
        }
    }
}
