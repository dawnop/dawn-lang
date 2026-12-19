cuda_tile.module @m {
  entry @res_layernorm_bf16_large(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<f32>, %arg5: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 4> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6 = constant <f32: 0.0> : tile<f32>
    %7, %8, %9 = for %10 in (%1 to %2, step %3) : tile<i32> iter_values(%11 = %4, %12 = %5, %13 = %6) -> (tile<f32>, tile<f32>, tile<f32>) {
      %14 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
      %15 = make_tensor_view %14, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xbf16, strides=[4096, 1]>
      %16 = make_partition_view %15 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
      %17, %18, %19 = get_tile_block_id : tile<i32>
      %20, %21 = load_view_tko weak %16[%17, %10] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
      %22 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
      %23 = make_tensor_view %22, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xbf16, strides=[4096, 1]>
      %24 = make_partition_view %23 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
      %25, %26 = load_view_tko weak %24[%17, %10] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
      %27 = ftof %20 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
      %28 = ftof %25 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
      %29 = addf %27, %28 rounding<nearest_even> : tile<1x1024xf32>
      %30 = constant <i32: 1024> : tile<i32>
      %31 = muli %10, %30 : tile<i32>
      %32 = constant <i32: 4096> : tile<i32>
      %33 = subi %32, %31 : tile<i32>
      %34 = constant <i32: 1024> : tile<i32>
      %35 = mini %34, %33 signed : tile<i32>
      %36 = itof %35 signed rounding<nearest_even> : tile<i32> -> tile<f32>
      %37 = reshape %29 : tile<1x1024xf32> -> tile<1024xf32>
      %38 = reduce %37 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%39: tile<f32>, %40: tile<f32>) {
        %41 = addf %39, %40 rounding<nearest_even> : tile<f32>
        yield %41 : tile<f32>
      }
      %42 = divf %38, %36 rounding<nearest_even> : tile<f32>
      %43 = reshape %42 : tile<f32> -> tile<1x1xf32>
      %44 = broadcast %43 : tile<1x1xf32> -> tile<1x1024xf32>
      %45 = subf %29, %44 rounding<nearest_even> : tile<1x1024xf32>
      %46 = constant <i32: 1024> : tile<i32>
      %47 = muli %10, %46 : tile<i32>
      %48 = reshape %47 : tile<i32> -> tile<1x1xi32>
      %49 = broadcast %48 : tile<1x1xi32> -> tile<1x1024xi32>
      %50 = iota : tile<1xi32>
      %51 = reshape %50 : tile<1xi32> -> tile<1x1xi32>
      %52 = broadcast %51 : tile<1x1xi32> -> tile<1x1024xi32>
      %53 = constant <i32: 0> : tile<1x1024xi32>
      %54 = muli %52, %53 : tile<1x1024xi32>
      %55 = addi %49, %54 : tile<1x1024xi32>
      %56 = iota : tile<1024xi32>
      %57 = reshape %56 : tile<1024xi32> -> tile<1x1024xi32>
      %58 = addi %55, %57 : tile<1x1024xi32>
      %59 = constant <i32: 4096> : tile<1x1024xi32>
      %60 = cmpi less_than %58, %59, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %61 = constant <f32: 0.0> : tile<1x1024xf32>
      %62 = select %60, %45, %61 : tile<1x1024xi1>, tile<1x1024xf32>
      %63 = mulf %62, %62 rounding<nearest_even> : tile<1x1024xf32>
      %64 = reshape %63 : tile<1x1024xf32> -> tile<1024xf32>
      %65 = reduce %64 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%66: tile<f32>, %67: tile<f32>) {
        %68 = addf %66, %67 rounding<nearest_even> : tile<f32>
        yield %68 : tile<f32>
      }
      %69 = addf %11, %36 rounding<nearest_even> : tile<f32>
      %70 = subf %42, %12 rounding<nearest_even> : tile<f32>
      %71 = constant <f32: 0.0> : tile<f32>
      %72 = cmpf greater_than ordered %11, %71 : tile<f32> -> tile<i1>
      %73 = divf %36, %69 rounding<nearest_even> : tile<f32>
      %74 = mulf %70, %73 rounding<nearest_even> : tile<f32>
      %75 = addf %12, %74 rounding<nearest_even> : tile<f32>
      %76 = select %72, %75, %42 : tile<i1>, tile<f32>
      %77 = constant <f32: 0.0> : tile<f32>
      %78 = cmpf greater_than ordered %11, %77 : tile<f32> -> tile<i1>
      %79 = addf %13, %65 rounding<nearest_even> : tile<f32>
      %80 = mulf %70, %70 rounding<nearest_even> : tile<f32>
      %81 = mulf %11, %36 rounding<nearest_even> : tile<f32>
      %82 = divf %81, %69 rounding<nearest_even> : tile<f32>
      %83 = mulf %80, %82 rounding<nearest_even> : tile<f32>
      %84 = addf %79, %83 rounding<nearest_even> : tile<f32>
      %85 = select %78, %84, %65 : tile<i1>, tile<f32>
      continue %69, %76, %85 : tile<f32>, tile<f32>, tile<f32>
    }
    %86 = constant <f32: 4096.0> : tile<f32>
    %87 = divf %9, %86 rounding<nearest_even> : tile<f32>
    %88 = addf %87, %arg4 rounding<nearest_even> : tile<f32>
    %89 = sqrt %88 rounding<nearest_even> : tile<f32>
    %90 = constant <i32: 0> : tile<i32>
    %91 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %92 = make_tensor_view %91, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xbf16, strides=[4096, 1]>
    %93 = make_partition_view %92 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
    %94, %95, %96 = get_tile_block_id : tile<i32>
    %97, %98 = load_view_tko weak %93[%94, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %99 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %100 = make_tensor_view %99, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xbf16, strides=[4096, 1]>
    %101 = make_partition_view %100 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
    %102, %103 = load_view_tko weak %101[%94, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %104 = ftof %97 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %105 = ftof %102 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %106 = addf %104, %105 rounding<nearest_even> : tile<1x1024xf32>
    %107 = constant <i32: 0> : tile<i32>
    %108 = reshape %8 : tile<f32> -> tile<1x1xf32>
    %109 = broadcast %108 : tile<1x1xf32> -> tile<1x1024xf32>
    %110 = subf %106, %109 rounding<nearest_even> : tile<1x1024xf32>
    %111 = reshape %89 : tile<f32> -> tile<1x1xf32>
    %112 = broadcast %111 : tile<1x1xf32> -> tile<1x1024xf32>
    %113 = divf %110, %112 rounding<nearest_even> : tile<1x1024xf32>
    %114 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %115 = make_tensor_view %114, shape = [1, 4096], strides = [4096, 1] : tensor_view<1x4096xf32, strides=[4096, 1]>
    %116 = make_partition_view %115 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %117, %118 = load_view_tko weak %116[%107, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %119 = mulf %113, %117 rounding<nearest_even> : tile<1x1024xf32>
    %120 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %121 = make_tensor_view %120, shape = [1, 4096], strides = [4096, 1] : tensor_view<1x4096xf32, strides=[4096, 1]>
    %122 = make_partition_view %121 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %123, %124 = load_view_tko weak %122[%107, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %125 = addf %119, %123 rounding<nearest_even> : tile<1x1024xf32>
    %126 = ftof %125 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %127 = assume div_by<16>, %arg5 : tile<ptr<bf16>>
    %128 = make_tensor_view %127, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xbf16, strides=[4096, 1]>
    %129 = make_partition_view %128 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>
    %130, %131, %132 = get_tile_block_id : tile<i32>
    %133 = constant <i32: 4> : tile<i32>
    %134 = muli %131, %133 : tile<i32>
    %135 = store_view_tko weak %126, %129[%94, %134] token=%0 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %136 = constant <i32: 1> : tile<i32>
    %137, %138 = load_view_tko weak %93[%94, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %139, %140 = load_view_tko weak %101[%94, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %141 = ftof %137 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %142 = ftof %139 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %143 = addf %141, %142 rounding<nearest_even> : tile<1x1024xf32>
    %144 = constant <i32: 0> : tile<i32>
    %145 = subf %143, %109 rounding<nearest_even> : tile<1x1024xf32>
    %146 = divf %145, %112 rounding<nearest_even> : tile<1x1024xf32>
    %147, %148 = load_view_tko weak %116[%144, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %149 = mulf %146, %147 rounding<nearest_even> : tile<1x1024xf32>
    %150, %151 = load_view_tko weak %122[%144, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %152 = addf %149, %150 rounding<nearest_even> : tile<1x1024xf32>
    %153 = ftof %152 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %154 = constant <i32: 4> : tile<i32>
    %155 = muli %131, %154 : tile<i32>
    %156 = constant <i32: 1> : tile<i32>
    %157 = addi %155, %156 : tile<i32>
    %158 = store_view_tko weak %153, %129[%94, %157] token=%135 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %159 = constant <i32: 2> : tile<i32>
    %160, %161 = load_view_tko weak %93[%94, %159] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %162, %163 = load_view_tko weak %101[%94, %159] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %164 = ftof %160 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %165 = ftof %162 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %166 = addf %164, %165 rounding<nearest_even> : tile<1x1024xf32>
    %167 = constant <i32: 0> : tile<i32>
    %168 = subf %166, %109 rounding<nearest_even> : tile<1x1024xf32>
    %169 = divf %168, %112 rounding<nearest_even> : tile<1x1024xf32>
    %170, %171 = load_view_tko weak %116[%167, %159] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %172 = mulf %169, %170 rounding<nearest_even> : tile<1x1024xf32>
    %173, %174 = load_view_tko weak %122[%167, %159] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %175 = addf %172, %173 rounding<nearest_even> : tile<1x1024xf32>
    %176 = ftof %175 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %177 = constant <i32: 4> : tile<i32>
    %178 = muli %131, %177 : tile<i32>
    %179 = constant <i32: 2> : tile<i32>
    %180 = addi %178, %179 : tile<i32>
    %181 = store_view_tko weak %176, %129[%94, %180] token=%158 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %182 = constant <i32: 3> : tile<i32>
    %183, %184 = load_view_tko weak %93[%94, %182] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %185, %186 = load_view_tko weak %101[%94, %182] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %187 = ftof %183 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %188 = ftof %185 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %189 = addf %187, %188 rounding<nearest_even> : tile<1x1024xf32>
    %190 = constant <i32: 0> : tile<i32>
    %191 = subf %189, %109 rounding<nearest_even> : tile<1x1024xf32>
    %192 = divf %191, %112 rounding<nearest_even> : tile<1x1024xf32>
    %193, %194 = load_view_tko weak %116[%190, %182] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %195 = mulf %192, %193 rounding<nearest_even> : tile<1x1024xf32>
    %196, %197 = load_view_tko weak %122[%190, %182] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %198 = addf %195, %196 rounding<nearest_even> : tile<1x1024xf32>
    %199 = ftof %198 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %200 = constant <i32: 4> : tile<i32>
    %201 = muli %131, %200 : tile<i32>
    %202 = constant <i32: 3> : tile<i32>
    %203 = addi %201, %202 : tile<i32>
    %204 = store_view_tko weak %199, %129[%94, %203] token=%181 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xbf16, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
